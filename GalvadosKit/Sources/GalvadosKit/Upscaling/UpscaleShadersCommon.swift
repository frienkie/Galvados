//
//  UpscaleShadersCommon.swift
//  GalvadosKit
//

import Metal
import os.log

/// 共享的 Metal 纹理缓存池，按槽位和尺寸复用中间纹理以减少每帧分配开销
final class UpscaleTexturePool {
    private struct Key: Equatable {
        let width: Int
        let height: Int
        let pixelFormat: MTLPixelFormat
        let usageRaw: UInt
    }

    private struct Entry {
        let key: Key
        let texture: MTLTexture
    }

    private var entries: [String: Entry] = [:]

    func texture(
        slot: String,
        device: MTLDevice,
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        usage: MTLTextureUsage
    ) -> MTLTexture? {
        guard width > 0, height > 0 else { return nil }
        let key = Key(width: width, height: height, pixelFormat: pixelFormat, usageRaw: usage.rawValue)
        if let existing = entries[slot], existing.key == key {
            return existing.texture
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = usage
        descriptor.storageMode = .private
        guard let created = device.makeTexture(descriptor: descriptor) else {
            return nil
        }
        entries[slot] = Entry(key: key, texture: created)
        return created
    }

    func clear() {
        entries.removeAll()
    }
}

/// 硬件 Blit 裁切与高质量双三次（Catmull-Rom）重采样公共 Metal 管线
final class UpscaleCommonPipelines {
    private let device: MTLDevice
    private let resamplePipeline: MTLComputePipelineState

    init?(device: MTLDevice) {
        self.device = device
        do {
            let options = MTLCompileOptions()
            options.mathMode = .fast
            let library = try device.makeLibrary(source: Self.commonMetalSource, options: options)
            guard let resampleFn = library.makeFunction(name: "bicubic_resample") else {
                Logger.wineKit.error("Common upscale shader function missing: bicubic_resample")
                return nil
            }
            self.resamplePipeline = try device.makeComputePipelineState(function: resampleFn)
        } catch {
            Logger.wineKit.error("Failed to compile common upscale Metal shaders: \(error.localizedDescription)")
            return nil
        }
    }

    /// 统一二维线程组派发计算
    func dispatch2D(encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let w = max(1, min(16, pipeline.threadExecutionWidth))
        let h = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / w))
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
    }

    /// 使用硬件 Blit 裁切源纹理；若覆盖整张纹理则零拷贝直接返回原纹理
    func cropIfNeeded(
        commandBuffer: MTLCommandBuffer,
        source: MTLTexture,
        cropRect: MTLRegion,
        pool: UpscaleTexturePool,
        slotPrefix: String
    ) -> MTLTexture? {
        let isFullTexture = cropRect.origin.x == 0
            && cropRect.origin.y == 0
            && cropRect.size.width == source.width
            && cropRect.size.height == source.height
        if isFullTexture {
            return source
        }
        guard let target = pool.texture(
            slot: slotPrefix,
            device: device,
            width: cropRect.size.width,
            height: cropRect.size.height,
            pixelFormat: source.pixelFormat,
            usage: [.shaderRead]
        ),
        let blit = commandBuffer.makeBlitCommandEncoder() else {
            return nil
        }
        blit.copy(
            from: source,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: cropRect.origin,
            sourceSize: cropRect.size,
            to: target,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        return target
    }

    /// 使用 Catmull-Rom 双三次滤波器将源纹理重采样至目标纹理
    func resample(
        commandBuffer: MTLCommandBuffer,
        source: MTLTexture,
        destination: MTLTexture
    ) -> Bool {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        encoder.setComputePipelineState(resamplePipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        dispatch2D(
            encoder: encoder,
            pipeline: resamplePipeline,
            width: destination.width,
            height: destination.height
        )
        encoder.endEncoding()
        return true
    }

    private static let commonMetalSource = #"""
#include <metal_stdlib>
using namespace metal;

// Catmull-Rom 四点解析权重（无分支，权重和恒为 1.0，无需额外归一化除法）
inline float4 catmull_rom_weights(float f) {
    float f2 = f * f;
    float f3 = f2 * f;
    return float4(
        -0.5f * f3 + f2 - 0.5f * f,
         1.5f * f3 - 2.5f * f2 + 1.0f,
        -1.5f * f3 + 2.0f * f2 + 0.5f * f,
         0.5f * f3 - 0.5f * f2
    );
}

kernel void bicubic_resample(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    float2 srcSize = float2(src.get_width(), src.get_height());
    float2 dstSize = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5f) / dstSize;
    float2 coord = uv * srcSize - 0.5f;
    int2 base = int2(floor(coord));
    float2 f = coord - float2(base);
    int maxX = int(srcSize.x) - 1;
    int maxY = int(srcSize.y) - 1;

    float4 wx = catmull_rom_weights(f.x);
    float4 wy = catmull_rom_weights(f.y);
    uint x0 = uint(clamp(base.x - 1, 0, maxX));
    uint x1 = uint(clamp(base.x,     0, maxX));
    uint x2 = uint(clamp(base.x + 1, 0, maxX));
    uint x3 = uint(clamp(base.x + 2, 0, maxX));

    float4 sum = float4(0.0f);
    for (int j = 0; j < 4; ++j) {
        uint y = uint(clamp(base.y + j - 1, 0, maxY));
        float4 row = float4(src.read(uint2(x0, y))) * wx.x
                   + float4(src.read(uint2(x1, y))) * wx.y
                   + float4(src.read(uint2(x2, y))) * wx.z
                   + float4(src.read(uint2(x3, y))) * wx.w;
        sum += row * wy[j];
    }
    dst.write(half4(clamp(sum, 0.0f, 1.0f)), gid);
}
"""#
}
