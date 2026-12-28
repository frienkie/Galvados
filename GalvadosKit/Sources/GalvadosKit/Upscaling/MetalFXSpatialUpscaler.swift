//
//  MetalFXSpatialUpscaler.swift
//  GalvadosKit
//

import Metal
import MetalFX
import os.log

/// 基于 Apple MetalFX Spatial Scaler 的实时空间超分辨率管线
final class MetalFXSpatialUpscaler: MetalUpscaler {
    private struct ScalerKey: Equatable {
        let inW: Int
        let inH: Int
        let outW: Int
        let outH: Int
        let inFormat: MTLPixelFormat
        let outFormat: MTLPixelFormat
    }

    private let device: MTLDevice
    private let common: UpscaleCommonPipelines
    private let pool = UpscaleTexturePool()
    private var scalerKey: ScalerKey?
    private var scaler: MTLFXSpatialScaler?

    init(device: MTLDevice, common: UpscaleCommonPipelines) {
        self.device = device
        self.common = common
    }

    func encode(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        sourceCropRect: MTLRegion,
        destinationTexture: MTLTexture
    ) -> Bool {
        let inW = sourceCropRect.size.width
        let inH = sourceCropRect.size.height
        let outW = destinationTexture.width
        let outH = destinationTexture.height
        guard inW > 0, inH > 0, outW > 0, outH > 0 else { return false }

        guard let cropped = common.cropIfNeeded(
            commandBuffer: commandBuffer,
            source: sourceTexture,
            cropRect: sourceCropRect,
            pool: pool,
            slotPrefix: "mfx_in"
        ) else {
            return false
        }

        // MetalFX Spatial 仅适用于放大或等比场景；缩小时自动回退双三次重采样
        guard outW >= inW, outH >= inH, MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            return common.resample(commandBuffer: commandBuffer, source: cropped, destination: destinationTexture)
        }

        let key = ScalerKey(
            inW: inW,
            inH: inH,
            outW: outW,
            outH: outH,
            inFormat: cropped.pixelFormat,
            outFormat: destinationTexture.pixelFormat
        )
        if scalerKey != key || scaler == nil {
            let descriptor = MTLFXSpatialScalerDescriptor()
            descriptor.inputWidth = inW
            descriptor.inputHeight = inH
            descriptor.outputWidth = outW
            descriptor.outputHeight = outH
            descriptor.colorTextureFormat = cropped.pixelFormat
            descriptor.outputTextureFormat = destinationTexture.pixelFormat
            descriptor.colorProcessingMode = .perceptual
            scaler = descriptor.makeSpatialScaler(device: device)
            scalerKey = scaler == nil ? nil : key
            if scaler == nil {
                Logger.wineKit.warning("MetalFX Spatial Scaler unavailable for current format; falling back to bicubic")
            }
        }

        guard let scaler else {
            return common.resample(commandBuffer: commandBuffer, source: cropped, destination: destinationTexture)
        }

        // MetalFX 要求输出纹理具备 .renderTarget 与 .shaderWrite 用途
        let requiredUsage: MTLTextureUsage = [.renderTarget, .shaderWrite, .shaderRead]
        let needsIntermediate = !destinationTexture.usage.contains(.renderTarget)
            || !destinationTexture.usage.contains(.shaderWrite)
        let targetTex: MTLTexture
        if needsIntermediate {
            guard let intermediate = pool.texture(
                slot: "mfx_out",
                device: device,
                width: outW,
                height: outH,
                pixelFormat: destinationTexture.pixelFormat,
                usage: requiredUsage
            ) else {
                return false
            }
            targetTex = intermediate
        } else {
            targetTex = destinationTexture
        }

        scaler.inputContentWidth = inW
        scaler.inputContentHeight = inH
        scaler.colorTexture = cropped
        scaler.outputTexture = targetTex
        scaler.encode(commandBuffer: commandBuffer)

        if needsIntermediate {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else {
                return false
            }
            blit.copy(
                from: targetTex,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: outW, height: outH, depth: 1),
                to: destinationTexture,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
        }
        return true
    }

    func resetCaches() {
        scaler = nil
        scalerKey = nil
        pool.clear()
    }
}
