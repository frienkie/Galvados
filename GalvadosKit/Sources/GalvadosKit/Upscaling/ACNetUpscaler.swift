//
//  ACNetUpscaler.swift
//  GalvadosKit
//
//  本文件内置的 ACNet F8B8 HDN 权重转换自官方开源项目：
//  https://github.com/TianZerL/ACNetGLSL (glsl/acnet/acnet_f8b8_hdn.glsl)
//
//  MIT License
//  Copyright (c) 2020 TianZer
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
//

import Metal
import os.log

/// 基于官方 ACNet F8B8 HDN 的 Metal FP16 实时超分辨率管线
final class ACNetUpscaler: MetalUpscaler {
    private let device: MTLDevice
    private let common: UpscaleCommonPipelines
    private let pool = UpscaleTexturePool()
    private let rgbToLumaPipeline: MTLComputePipelineState
    private let headPipeline: MTLComputePipelineState
    private let bodyPipelines: [MTLComputePipelineState]
    private let upscalePipeline: MTLComputePipelineState
    private let pixelShufflePipeline: MTLComputePipelineState

    init?(device: MTLDevice, common: UpscaleCommonPipelines) {
        self.device = device
        self.common = common
        do {
            let options = MTLCompileOptions()
            options.mathMode = .fast
            let library = try device.makeLibrary(source: Self.metalSource, options: options)
            guard let lumaFn = library.makeFunction(name: "acnet_rgb_to_luma"),
                  let headFn = library.makeFunction(name: "acnet_head"),
                  let upFn = library.makeFunction(name: "acnet_upscale"),
                  let psFn = library.makeFunction(name: "acnet_pixel_shuffle") else {
                Logger.wineKit.error("ACNet core shader functions missing")
                return nil
            }
            var bodies: [MTLComputePipelineState] = []
            bodies.reserveCapacity(8)
            for idx in 0..<8 {
                guard let fn = library.makeFunction(name: "acnet_body_\(idx)") else {
                    Logger.wineKit.error("ACNet body shader function missing: acnet_body_\(idx)")
                    return nil
                }
                bodies.append(try device.makeComputePipelineState(function: fn))
            }
            self.rgbToLumaPipeline = try device.makeComputePipelineState(function: lumaFn)
            self.headPipeline = try device.makeComputePipelineState(function: headFn)
            self.bodyPipelines = bodies
            self.upscalePipeline = try device.makeComputePipelineState(function: upFn)
            self.pixelShufflePipeline = try device.makeComputePipelineState(function: psFn)
        } catch {
            Logger.wineKit.error("Failed to compile ACNet Metal pipeline: \(error.localizedDescription)")
            return nil
        }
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
            slotPrefix: "acnet_in"
        ) else {
            return false
        }

        let featUsage: MTLTextureUsage = [.shaderRead, .shaderWrite]
        guard let lumaTex = pool.texture(
            slot: "acnet_luma", device: device, width: inW, height: inH,
            pixelFormat: .r16Float, usage: featUsage
        ),
        let tmp1a = pool.texture(
            slot: "acnet_tmp1a", device: device, width: inW, height: inH,
            pixelFormat: .rgba16Float, usage: featUsage
        ),
        let tmp1b = pool.texture(
            slot: "acnet_tmp1b", device: device, width: inW, height: inH,
            pixelFormat: .rgba16Float, usage: featUsage
        ),
        let tmp2a = pool.texture(
            slot: "acnet_tmp2a", device: device, width: inW, height: inH,
            pixelFormat: .rgba16Float, usage: featUsage
        ),
        let tmp2b = pool.texture(
            slot: "acnet_tmp2b", device: device, width: inW, height: inH,
            pixelFormat: .rgba16Float, usage: featUsage
        ) else {
            return false
        }

        let upW = inW * 2
        let upH = inH * 2
        let exactMatch = (upW == outW && upH == outH)
        let targetForShuffle: MTLTexture
        if exactMatch {
            targetForShuffle = destinationTexture
        } else {
            guard let tempUp = pool.texture(
                slot: "acnet_up2x", device: device, width: upW, height: upH,
                pixelFormat: destinationTexture.pixelFormat, usage: [.shaderRead, .shaderWrite]
            ) else {
                return false
            }
            targetForShuffle = tempUp
        }

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        // 1. 提取亮度通道
        encoder.setComputePipelineState(rgbToLumaPipeline)
        encoder.setTexture(cropped, index: 0)
        encoder.setTexture(lumaTex, index: 1)
        common.dispatch2D(encoder: encoder, pipeline: rgbToLumaPipeline, width: inW, height: inH)

        // 2. Head Conv (1 -> 8) 写入 tmp1a/tmp1b
        encoder.setComputePipelineState(headPipeline)
        encoder.setTexture(lumaTex, index: 0)
        encoder.setTexture(tmp1a, index: 1)
        encoder.setTexture(tmp1b, index: 2)
        common.dispatch2D(encoder: encoder, pipeline: headPipeline, width: inW, height: inH)

        // 3. Body Blocks 1..8 乒乓复用 tmp1 <-> tmp2
        var curA = tmp1a
        var curB = tmp1b
        var nxtA = tmp2a
        var nxtB = tmp2b
        for blk in 0..<8 {
            encoder.setComputePipelineState(bodyPipelines[blk])
            encoder.setTexture(curA, index: 0)
            encoder.setTexture(curB, index: 1)
            encoder.setTexture(nxtA, index: 2)
            encoder.setTexture(nxtB, index: 3)
            common.dispatch2D(encoder: encoder, pipeline: bodyPipelines[blk], width: inW, height: inH)
            swap(&curA, &nxtA)
            swap(&curB, &nxtB)
        }

        // 4. Upscale Conv (8 -> 4) + 残差相加
        encoder.setComputePipelineState(upscalePipeline)
        encoder.setTexture(curA, index: 0)
        encoder.setTexture(curB, index: 1)
        encoder.setTexture(lumaTex, index: 2)
        encoder.setTexture(nxtA, index: 3)
        common.dispatch2D(encoder: encoder, pipeline: upscalePipeline, width: inW, height: inH)

        // 5. 2x Sub-Pixel Shuffle + Catmull-Rom 色度合成
        encoder.setComputePipelineState(pixelShufflePipeline)
        encoder.setTexture(cropped, index: 0)
        encoder.setTexture(nxtA, index: 1)
        encoder.setTexture(targetForShuffle, index: 2)
        common.dispatch2D(encoder: encoder, pipeline: pixelShufflePipeline, width: upW, height: upH)
        encoder.endEncoding()

        if !exactMatch {
            return common.resample(
                commandBuffer: commandBuffer,
                source: targetForShuffle,
                destination: destinationTexture
            )
        }
        return true
    }

    func resetCaches() {
        pool.clear()
    }

    private static let metalSource: String = #"""
#include <metal_stdlib>
using namespace metal;

inline half4 sample_clamped(texture2d<half, access::read> tex, int2 pos, int2 offset) {
    int maxX = int(tex.get_width()) - 1;
    int maxY = int(tex.get_height()) - 1;
    uint2 p = uint2(clamp(pos.x + offset.x, 0, maxX), clamp(pos.y + offset.y, 0, maxY));
    return tex.read(p);
}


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

inline half4 sample_catmull_rom(texture2d<half, access::read> tex, float2 uv, float2 size) {
    float2 coord = uv * size - 0.5f;
    int2 base = int2(floor(coord));
    float2 f = coord - float2(base);
    int maxX = int(size.x) - 1;
    int maxY = int(size.y) - 1;

    float4 wx = catmull_rom_weights(f.x);
    float4 wy = catmull_rom_weights(f.y);
    uint x0 = uint(clamp(base.x - 1, 0, maxX));
    uint x1 = uint(clamp(base.x,     0, maxX));
    uint x2 = uint(clamp(base.x + 1, 0, maxX));
    uint x3 = uint(clamp(base.x + 2, 0, maxX));

    float4 sum = float4(0.0f);
    for (int j = 0; j < 4; ++j) {
        uint y = uint(clamp(base.y + j - 1, 0, maxY));
        float4 row = float4(tex.read(uint2(x0, y))) * wx.x
                   + float4(tex.read(uint2(x1, y))) * wx.y
                   + float4(tex.read(uint2(x2, y))) * wx.z
                   + float4(tex.read(uint2(x3, y))) * wx.w;
        sum += row * wy[j];
    }
    return half4(clamp(sum, 0.0f, 1.0f));
}

kernel void acnet_rgb_to_luma(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dstLuma [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dstLuma.get_width() || gid.y >= dstLuma.get_height()) { return; }
    half4 rgba = src.read(gid);
    half y = dot(rgba.rgb, half3(0.2126h, 0.7152h, 0.0722h));
    dstLuma.write(half4(y, 0.0h, 0.0h, 1.0h), gid);
}

kernel void acnet_head(
    texture2d<half, access::read> srcLuma [[texture(0)]],
    texture2d<half, access::write> dst0 [[texture(1)]],
    texture2d<half, access::write> dst1 [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half s00 = sample_clamped(srcLuma, pos, int2(-1, -1)).x;
    half s10 = sample_clamped(srcLuma, pos, int2(0, -1)).x;
    half s20 = sample_clamped(srcLuma, pos, int2(1, -1)).x;
    half s01 = sample_clamped(srcLuma, pos, int2(-1, 0)).x;
    half s11 = sample_clamped(srcLuma, pos, int2(0, 0)).x;
    half s21 = sample_clamped(srcLuma, pos, int2(1, 0)).x;
    half s02 = sample_clamped(srcLuma, pos, int2(-1, 1)).x;
    half s12 = sample_clamped(srcLuma, pos, int2(0, 1)).x;
    half s22 = sample_clamped(srcLuma, pos, int2(1, 1)).x;
    half4 r0 = half4(0.02339131h, -0.05369066h, 0.01386808h, -0.1079669h);
    r0 += half4(-0.8324125h, 0.9792309h, 0.4390296h, -1.609712h) * s00;
    r0 += half4(0.5540275h, -0.1127852h, 1.178841h, -0.4226604h) * s10;
    r0 += half4(0.4479813h, 0.6924998h, -0.07455559h, -0.5101584h) * s20;
    r0 += half4(0.7986842h, 2.385284h, 0.7812117h, -3.608405h) * s01;
    r0 += half4(-6.953564h, -4.064861h, -4.307677h, 5.880962h) * s11;
    r0 += half4(3.356355h, -1.090654h, 0.8946876h, 0.4454574h) * s21;
    r0 += half4(0.09952342h, 0.1133291h, 0.1828868h, -0.1606519h) * s02;
    r0 += half4(2.938326h, 0.7060379h, 0.8609803h, -0.1983859h) * s12;
    r0 += half4(-0.4017263h, 0.3090192h, 0.5376545h, 0.0903868h) * s22;
    r0 = max(r0, half4(0.0h)) + half4(-0.528495h, -0.6519189h, 0.7412286h, -0.3365202h) * min(r0, half4(0.0h));
    half4 r1 = half4(-0.179226h, 0.07659215h, 3.167064h, -2.669166h);
    r1 += half4(0.2820395h, 0.2616338h, 1.477307h, -0.708338h) * s00;
    r1 += half4(-0.4549604h, 1.400122h, -0.5454532h, -0.4732345h) * s10;
    r1 += half4(-2.707231h, 0.4466188h, 1.24574h, -0.6937186h) * s20;
    r1 += half4(0.549171h, 1.791925h, 0.3201039h, -0.5390293h) * s01;
    r1 += half4(-0.6653668h, -11.7962h, -11.64286h, 8.262481h) * s11;
    r1 += half4(0.5393669h, 1.579971h, -1.32965h, -1.152757h) * s21;
    r1 += half4(-1.24197h, 0.3385084h, 1.042259h, -0.8762881h) * s02;
    r1 += half4(0.7197071h, 1.528452h, -0.510905h, -0.4668954h) * s12;
    r1 += half4(0.1151464h, 0.06217607h, 1.041886h, -0.4393547h) * s22;
    r1 = max(r1, half4(0.0h)) + half4(0.3329287h, 0.01005293h, 0.9581052h, -0.05341442h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_0(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(-0.9960351h, 0.1369142h, 0.1600555h, 0.1772961h);
    r0 += half4x4(half4(0.128265h, 0.08998736h, -0.006449913h, -0.2807728h), half4(0.0133028h, -0.01019965h, -0.0680421h, -0.2520351h), half4(0.06425544h, -0.3074633h, -0.0107413h, 0.02917494h), half4(-0.1129869h, -0.04653143h, -0.1124405h, 0.3169396h)) * a00;
    r0 += half4x4(half4(-0.1485277h, -0.1003113h, -0.2220145h, -0.1339664h), half4(0.04714542h, 0.2804212h, -0.03965259h, -0.02168686h), half4(-0.09308089h, -0.1840534h, 0.3763922h, 0.07034718h), half4(-0.1915649h, -0.2884831h, -0.224419h, -0.08331919h)) * a10;
    r0 += half4x4(half4(-0.05718065h, -0.0494064h, -0.2778916h, -0.002868393h), half4(0.07461025h, -0.1459164h, 0.06913698h, -0.05597732h), half4(0.04028679h, -0.2091205h, -0.007282174h, -0.492348h), half4(0.08201087h, 0.2545851h, -0.1843455h, -0.09083754h)) * a20;
    r0 += half4x4(half4(-0.02657602h, 0.05120293h, -0.1727598h, -0.2673787h), half4(-0.06141681h, -0.06355786h, 0.007007112h, -0.0988929h), half4(-0.1214082h, 0.2805234h, -0.3429808h, 0.9359734h), half4(0.03651866h, 0.02496683h, -0.001630164h, 0.08078764h)) * a01;
    r0 += half4x4(half4(0.09855646h, 0.2227065h, -0.3504322h, 0.1839109h), half4(0.6040882h, -0.5506463h, 0.1950522h, 0.2351613h), half4(0.2900548h, -0.06106447h, 0.02145892h, -1.800357h), half4(-0.4585777h, 0.3442604h, -0.03063312h, -0.0673362h)) * a11;
    r0 += half4x4(half4(-0.113297h, -0.03040599h, -0.3791936h, -0.06715563h), half4(-0.1676232h, 0.04679633h, -0.4771781h, -0.05596159h), half4(0.0127011h, 0.09843674h, -0.09993428h, 0.4760967h), half4(0.04736811h, -0.1098074h, 0.03704387h, -0.02997797h)) * a21;
    r0 += half4x4(half4(-0.05036424h, -0.05092228h, -0.2422416h, 0.05067394h), half4(-0.001263586h, 0.0977416h, 0.1275933h, -0.1999109h), half4(0.2289785h, -0.03338614h, 0.03420669h, -0.6483364h), half4(-0.032242h, -0.07950274h, -0.1350016h, -0.1519781h)) * a02;
    r0 += half4x4(half4(-0.1296085h, -0.04537558h, -0.2333042h, 0.03894908h), half4(0.2192562h, 0.04897068h, 0.113233h, -0.02178916h), half4(0.1234219h, 0.2210293h, 0.299557h, 0.5643358h), half4(-0.06876672h, -0.1134065h, 0.03981532h, -0.09462704h)) * a12;
    r0 += half4x4(half4(-0.2053136h, -0.0683772h, -0.2075711h, 0.06027553h), half4(-0.16695h, 0.01676626h, -0.4375583h, -0.1806316h), half4(0.1033323h, -0.008943253h, -0.1035581h, 0.2495962h), half4(0.1338745h, -0.0615111h, 0.3138384h, 0.2256543h)) * a22;
    r0 += half4x4(half4(-0.2879561h, 0.4782557h, 0.563188h, -0.8117965h), half4(0.1618008h, 0.1651495h, 0.06000142h, 0.1479189h), half4(-0.05534183h, 0.06025617h, -0.06184953h, 0.3126389h), half4(-0.1255325h, -0.03568496h, -0.1080184h, 0.1053243h)) * b00;
    r0 += half4x4(half4(-0.05431312h, -0.04450613h, -0.5536676h, -0.2270012h), half4(0.1195567h, -0.09358027h, -0.05752591h, -0.04059689h), half4(0.08300192h, 0.4160824h, 0.01607635h, 0.1786033h), half4(0.1571688h, -0.006166683h, 0.05164696h, 0.03435642h)) * b10;
    r0 += half4x4(half4(-0.1403071h, 0.1782115h, -0.05813691h, 0.5988286h), half4(0.003928352h, 0.01772179h, -0.09405644h, -0.06443593h), half4(-0.109604h, 0.1463258h, -0.06055849h, -0.0003416299h), half4(-0.1511619h, -0.0001696166h, 0.0346828h, 0.02061702h)) * b20;
    r0 += half4x4(half4(-0.006316774h, -0.2659216h, 0.01347893h, 1.010828h), half4(0.2071854h, 0.004578207h, -0.03432209h, 0.04728099h), half4(0.09768908h, -0.08485887h, 0.2505511h, -0.09530194h), half4(-0.008745594h, 0.04814505h, 0.01179089h, 0.0881419h)) * b01;
    r0 += half4x4(half4(0.2418978h, 0.1118901h, -0.5670164h, -1.100557h), half4(0.579715h, 0.1098165h, 0.05651034h, -0.1183767h), half4(0.3504532h, -0.4616008h, 0.2078438h, -0.3888626h), half4(2.131955h, -0.02907098h, 0.2223233h, 0.153284h)) * b11;
    r0 += half4x4(half4(-0.2233345h, -0.6047192h, 0.2674162h, -0.5256424h), half4(0.1614843h, 0.1310727h, 0.06268583h, -0.132073h), half4(0.04029297h, -0.0688025h, -0.03103217h, -0.1297233h), half4(0.1329652h, 0.005014802h, 0.03486364h, -0.1439572h)) * b21;
    r0 += half4x4(half4(-0.1795556h, 0.2386078h, 0.0976448h, 1.045299h), half4(0.06169876h, -0.10166h, -0.03362662h, 0.02390672h), half4(-0.144376h, 0.03801343h, -0.08845636h, -0.0609595h), half4(0.02018772h, 0.007684249h, -0.08189015h, -0.2055076h)) * b02;
    r0 += half4x4(half4(-0.372045h, -0.1629922h, -0.6076982h, 0.5234485h), half4(-0.02338369h, 0.06714191h, 0.2469398h, -0.1317321h), half4(0.01355299h, -0.06289419h, -0.0403328h, -0.06720207h), half4(-0.01151251h, 0.0350286h, 0.1047787h, -0.05074084h)) * b12;
    r0 += half4x4(half4(-0.1850094h, 0.4036576h, 0.4530543h, -0.4281591h), half4(0.08026034h, -0.08295178h, -0.008910775h, -0.1056551h), half4(-0.07596444h, -0.03159817h, -0.1614779h, 0.2021374h), half4(-0.01035259h, -0.01861647h, -0.1383007h, 0.1021056h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.2491056h, -1.00464h, 0.5782749h, -0.411722h) * min(r0, half4(0.0h));
    half4 r1 = half4(0.1170853h, -0.01006653h, 0.1479554h, 0.1430588h);
    r1 += half4x4(half4(-0.1464763h, 0.1422856h, 0.01203436h, 0.03421645h), half4(-0.3399405h, 0.2851614h, -0.01515107h, 0.301116h), half4(0.1903065h, 0.176497h, 0.1227274h, -0.04113316h), half4(0.1144715h, -0.1822129h, 0.01223642h, -0.2133165h)) * a00;
    r1 += half4x4(half4(-0.02841261h, -0.1991151h, 0.004894275h, -0.1266702h), half4(-0.1346136h, -0.4226203h, -0.04706373h, 0.1827957h), half4(0.2329722h, -0.05671454h, -0.09746423h, -0.3291419h), half4(-0.03085423h, 0.2919154h, 0.01640582h, -0.230066h)) * a10;
    r1 += half4x4(half4(0.006519129h, -0.02181381h, -0.01400079h, -0.04888609h), half4(-0.1140654h, 0.1490417h, 0.01775189h, -0.08073803h), half4(-0.109706h, -0.09175619h, 0.07090072h, -0.1046793h), half4(-0.03796449h, -0.350317h, 0.03192468h, 0.1508187h)) * a20;
    r1 += half4x4(half4(-0.05115723h, 0.1380306h, 0.03910535h, 0.06785808h), half4(-0.1998651h, -0.2286419h, -0.02401773h, 0.07691306h), half4(0.4051026h, -0.4128369h, -0.1041541h, 0.157506h), half4(0.1142586h, 0.223826h, 0.02714025h, -0.06581376h)) * a01;
    r1 += half4x4(half4(0.2029609h, 0.1706563h, -9.947507e-05h, -0.07556725h), half4(0.2707893h, 0.1393271h, -0.04974161h, -0.8215315h), half4(-0.8993441h, 0.8497447h, 0.3899185h, -0.8426711h), half4(-0.7226968h, -0.2794862h, 0.08485965h, 0.5877784h)) * a11;
    r1 += half4x4(half4(-0.09865277h, -0.09129081h, -0.006539292h, -0.1945286h), half4(-0.3158002h, -0.2559596h, 0.03837528h, -0.5926283h), half4(-0.1084343h, 0.06610712h, -0.06851501h, 0.2710968h), half4(0.07492935h, -0.1053831h, 0.03775075h, 0.3863083h)) * a21;
    r1 += half4x4(half4(0.1550931h, -0.0270748h, 0.007136806h, 0.03194345h), half4(-0.1658713h, -0.1241314h, 0.001060459h, -0.05410085h), half4(0.09861556h, 0.215849h, 0.03503646h, 0.1024538h), half4(0.00049834h, 0.02673129h, -0.003719252h, 0.003405943h)) * a02;
    r1 += half4x4(half4(-0.01252015h, 0.06949579h, -0.0123339h, -0.01617703h), half4(-0.03627869h, -0.2065965h, -0.05808371h, -0.2634169h), half4(0.4514083h, -0.4426257h, -0.09027701h, 0.05810649h), half4(-0.1028065h, 0.2733758h, 0.05644019h, 0.2703777h)) * a12;
    r1 += half4x4(half4(-0.01021085h, 0.005819052h, -0.00217672h, 0.07974766h), half4(-0.04090369h, 0.3233428h, 0.044881h, -0.3484657h), half4(0.06183932h, 0.1695958h, 0.1621868h, 0.01879965h), half4(0.0280222h, -0.264847h, -0.07009762h, 0.4656124h)) * a22;
    r1 += half4x4(half4(-0.1719379h, -0.3402173h, 0.05418174h, -0.3989849h), half4(-0.01860279h, -0.1502188h, -0.03432058h, -0.07160791h), half4(0.1472946h, -0.03946653h, 0.002057603h, -0.04006995h), half4(-0.02196415h, -0.06286308h, -0.03476886h, -0.002889373h)) * b00;
    r1 += half4x4(half4(-0.6197618h, 0.4278272h, -0.1186845h, -0.007127059h), half4(0.01179266h, 0.1815485h, -0.03542121h, -0.08625858h), half4(-0.02690801h, -0.2517803h, 0.01048423h, -0.01583897h), half4(0.02506183h, -0.001104424h, -0.02055822h, 0.05328689h)) * b10;
    r1 += half4x4(half4(-0.0503958h, -0.240823h, -0.04914981h, -0.005617895h), half4(-0.168389h, 0.06307552h, -0.01245446h, 0.07847991h), half4(0.02264393h, -0.3623955h, 0.006616578h, -0.02050237h), half4(0.02242162h, 0.06944638h, -0.02754492h, -0.02771094h)) * b20;
    r1 += half4x4(half4(1.311793h, -0.1659107h, -0.1653647h, -0.3235014h), half4(0.2808588h, -0.02415074h, 0.04065321h, 0.01433521h), half4(0.0001681803h, 0.1621054h, 0.01671175h, -0.2238851h), half4(-0.02572319h, 0.1209509h, 0.01814128h, 0.07429006h)) * b01;
    r1 += half4x4(half4(0.299166h, -0.4182081h, 0.3488831h, 0.04295666h), half4(-0.2124953h, 0.06326449h, 0.0933054h, -0.002129527h), half4(0.1193441h, 0.6037078h, 1.006091h, -0.1793021h), half4(0.04607084h, -0.1913671h, 0.09082691h, -0.1960725h)) * b11;
    r1 += half4x4(half4(0.3754728h, 0.6470742h, -0.0591301h, -0.06197311h), half4(0.009240997h, 0.174255h, 0.03977796h, 0.1821075h), half4(-0.2050686h, -0.1718423h, 0.0109965h, 0.2752552h), half4(-0.04169931h, 0.04848204h, 0.007181167h, 0.105647h)) * b21;
    r1 += half4x4(half4(-0.1845319h, 0.08463367h, -0.1830993h, -0.1442711h), half4(0.06007146h, 0.08688193h, -0.01146733h, 0.04269918h), half4(0.04537567h, -0.09968097h, 0.01947862h, -0.08954245h), half4(-0.1114605h, 0.04502759h, 0.006467665h, 0.04831074h)) * b02;
    r1 += half4x4(half4(0.6920884h, 0.09889839h, -0.2813334h, 0.6629589h), half4(0.04055986h, -0.1577624h, 0.04545971h, 0.05680298h), half4(-0.1246018h, 0.1768868h, 0.02076032h, 0.06367542h), half4(-0.1540066h, 0.2145666h, 0.0002617327h, 0.006205846h)) * b12;
    r1 += half4x4(half4(-0.2386134h, 0.06530052h, -0.02477475h, 0.511847h), half4(0.002451409h, -0.03411621h, -0.01014694h, -0.03624219h), half4(0.03195918h, -0.01596862h, -0.005259495h, 0.1637274h), half4(0.02132939h, -0.04993778h, -0.009930565h, -0.08203705h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(0.5986393h, -0.3511914h, 1.010706h, -0.6036875h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_1(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(0.2782257h, 0.6198657h, -0.435626h, -0.5500605h);
    r0 += half4x4(half4(0.2231272h, 0.009390844h, 0.1215032h, -0.01242861h), half4(-0.03670773h, -0.02902845h, -0.02946207h, -0.06299543h), half4(-1.02737h, -0.01649235h, 0.04117643h, 0.03140789h), half4(-0.04953391h, 0.03902645h, -0.277534h, 0.0004519781h)) * a00;
    r0 += half4x4(half4(0.08926019h, -0.008349388h, 0.3246483h, 0.01355316h), half4(0.004979861h, 0.01142153h, -0.1895371h, -0.05574508h), half4(0.2732798h, -0.1765332h, -0.6720871h, 0.2252799h), half4(-0.1781463h, 0.003467341h, -0.229804h, 0.00496999h)) * a10;
    r0 += half4x4(half4(-0.002928063h, -0.06957824h, 0.1279295h, -0.04629093h), half4(0.1008977h, -0.004428357h, -0.1276019h, 0.007691465h), half4(0.2626961h, -0.07400118h, 0.07511702h, 0.1105044h), half4(-0.1284099h, 0.01975651h, -0.1470259h, 0.04743238h)) * a20;
    r0 += half4x4(half4(0.2764627h, 0.1198981h, 0.157915h, 0.1155291h), half4(-0.00720102h, -0.003641764h, -0.211717h, -0.173416h), half4(-0.140983h, -0.4077566h, -0.618174h, 0.2292045h), half4(-0.1222782h, -0.01085777h, -0.2515548h, 0.05077638h)) * a01;
    r0 += half4x4(half4(0.02765286h, -0.1847518h, -2.571772h, -0.1004316h), half4(-0.5406351h, 0.02218586h, 0.3154209h, 0.2550109h), half4(0.1269046h, 0.6696309h, 0.8302046h, -0.7068208h), half4(-0.3104039h, 0.08824682h, -0.2919295h, -0.07350302h)) * a11;
    r0 += half4x4(half4(-0.4027541h, 0.1443967h, 0.1620733h, -0.1123081h), half4(-0.1647119h, -0.065641h, -0.1652272h, 0.06313644h), half4(-0.3528768h, -0.2647029h, 0.2646074h, 0.1663096h), half4(-0.5761305h, -0.02301303h, -0.2232137h, 0.0516015h)) * a21;
    r0 += half4x4(half4(0.01971305h, 0.03909524h, 0.4099711h, -0.1494992h), half4(-0.06420315h, 0.02910634h, -0.415669h, -0.1011246h), half4(0.3979886h, -0.1230743h, 0.2280221h, 0.1801313h), half4(-0.1664188h, -0.04150841h, -0.2686266h, 0.03503457h)) * a02;
    r0 += half4x4(half4(-0.1983487h, -0.04104096h, -0.1130117h, 0.100408h), half4(-0.2573459h, -0.101079h, 0.03484738h, -0.1206896h), half4(-1.142565h, -0.2296065h, 0.2993951h, 0.2219307h), half4(-0.5944848h, -0.002535403h, -0.2070052h, 0.05844023h)) * a12;
    r0 += half4x4(half4(0.1206784h, 0.1634639h, 0.08486027h, -0.1533789h), half4(0.01690165h, -0.2434304h, -0.3479241h, -0.002129323h), half4(0.4921573h, -0.1960293h, -0.1023078h, 0.03616968h), half4(-0.1452732h, -0.04434432h, -0.2722349h, 0.01893127h)) * a22;
    r0 += half4x4(half4(0.3838223h, -0.09881604h, -0.2613891h, 0.03940593h), half4(0.1338584h, -0.004050742h, 0.1570806h, 0.01515048h), half4(0.1223613h, 0.01240394h, -0.0457883h, -0.02336964h), half4(-0.3479486h, 0.04722971h, 0.03547307h, -0.05250584h)) * b00;
    r0 += half4x4(half4(-0.2227232h, -0.02676475h, 0.6459956h, 0.1354644h), half4(0.06650629h, 0.04799605h, 0.1299003h, -0.07970125h), half4(-0.02680371h, -0.1432964h, 0.2752243h, 0.2066977h), half4(-0.154033h, -0.1667524h, -0.3141482h, 0.005033912h)) * b10;
    r0 += half4x4(half4(0.4053444h, -0.09161337h, -0.06107957h, -0.3226904h), half4(-0.02390899h, 0.03854192h, -0.005938511h, -0.03033395h), half4(-0.1171567h, 0.1040527h, -0.1610258h, 0.07436001h), half4(0.08746472h, -0.1448464h, -0.3182775h, 0.02198273h)) * b20;
    r0 += half4x4(half4(-0.1467881h, 0.0475751h, 0.7925573h, -0.01638064h), half4(0.3562247h, -0.0243125h, 0.4357203h, -0.008779384h), half4(-0.1107385h, -0.03062771h, -0.1875453h, -0.1075604h), half4(-0.1337427h, -0.2028746h, -0.03329834h, 0.1474306h)) * b01;
    r0 += half4x4(half4(0.0722156h, 0.08879872h, -0.500461h, -0.4768141h), half4(0.5487634h, 0.06113922h, 0.5359548h, -0.1371838h), half4(0.7699058h, -0.5163382h, 1.013818h, -0.531727h), half4(-0.1605039h, -0.7969142h, 0.3089911h, -0.1212813h)) * b11;
    r0 += half4x4(half4(0.5559578h, 0.1058904h, -1.450224h, -0.5005854h), half4(0.2801012h, 0.05360269h, 0.2001712h, 0.0002333083h), half4(-0.2769995h, 0.1788724h, -0.3073924h, 0.2453372h), half4(-0.4691544h, -0.2943139h, 0.01985676h, -0.03597375h)) * b21;
    r0 += half4x4(half4(0.3075439h, -0.2078007h, -0.005555812h, 0.1656093h), half4(0.2463032h, 0.06024987h, 0.9929188h, 0.01197324h), half4(-0.1938982h, 0.02861267h, -0.4549441h, 0.02099397h), half4(-0.1163057h, -0.06004969h, -0.1176215h, 0.09702282h)) * b02;
    r0 += half4x4(half4(0.05998107h, -0.1376805h, -0.3347913h, 0.400234h), half4(0.2989077h, -0.2615387h, 0.4206482h, 0.3138179h), half4(-0.5353801h, 0.09362155h, -0.07451179h, 0.110745h), half4(-0.6079848h, -0.1593995h, -0.1209264h, 0.01989479h)) * b12;
    r0 += half4x4(half4(-1.875835h, 0.1950828h, -0.5126673h, -0.04851793h), half4(0.2753986h, -0.1922171h, 0.0723269h, 0.06189909h), half4(0.3947152h, 0.2422288h, -0.06908276h, 0.08394702h), half4(-0.1008176h, -0.04980594h, -0.1729681h, 0.04082263h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.0366857h, -0.2081539h, 1.009287h, -0.8031529h) * min(r0, half4(0.0h));
    half4 r1 = half4(-0.8422942h, -0.05019987h, 0.1339298h, 0.6680322h);
    r1 += half4x4(half4(-0.1515434h, -0.08962653h, 0.05166553h, -0.0641192h), half4(0.2097838h, 0.5288233h, 0.004889205h, 0.05894098h), half4(-0.005908772h, 1.264636h, -0.09226977h, -0.2602422h), half4(-0.4846619h, -0.3251602h, -0.02647177h, 0.07258486h)) * a00;
    r1 += half4x4(half4(0.177779h, -0.1599038h, 0.05841665h, 0.07215101h), half4(0.008563729h, -0.03889096h, 0.0008802555h, -0.01441678h), half4(-0.6909646h, -0.6781471h, -0.03044402h, -0.0904145h), half4(-0.5533767h, -0.1398181h, -0.03277055h, 0.1256401h)) * a10;
    r1 += half4x4(half4(0.007132275h, 0.01827061h, 0.03211658h, 0.1112367h), half4(-0.1027367h, -0.0383862h, -0.006488589h, 0.05227861h), half4(0.4127079h, 0.05190029h, -0.06046531h, -0.4082524h), half4(-0.6490738h, -0.008619874h, -0.02447274h, 0.01611038h)) * a20;
    r1 += half4x4(half4(0.2644103h, -0.08565898h, 0.006122635h, -0.01927668h), half4(-0.08430743h, 0.1831883h, -0.02468862h, -0.07172585h), half4(-0.5986642h, -0.4366007h, -0.0808316h, 0.1233273h), half4(-0.6376468h, 0.07220715h, -0.03148904h, 0.01590027h)) * a01;
    r1 += half4x4(half4(-1.152894h, 0.6465983h, -0.4766789h, 0.3275894h), half4(-0.5467343h, 0.0707148h, 0.04906007h, -1.065841h), half4(-0.2189481h, -0.03388308h, 0.1847334h, -0.4152803h), half4(-0.4871964h, 0.03316974h, -0.0612056h, 0.02462801h)) * a11;
    r1 += half4x4(half4(-0.1461048h, -0.2278499h, -0.02219689h, 0.0740113h), half4(-0.2124039h, 0.02052704h, -0.006240671h, -0.1130922h), half4(0.2618138h, 0.09176598h, 0.05978611h, 0.1299881h), half4(-0.7424006h, 0.208797h, -0.03178793h, -0.004833088h)) * a21;
    r1 += half4x4(half4(0.431244h, -0.05324457h, 0.0574557h, 0.0269834h), half4(0.04835721h, -0.2373544h, -0.05484895h, 0.02840553h), half4(0.2166521h, -0.1349136h, -0.03080982h, -0.1758414h), half4(-0.6651541h, -0.05388578h, -0.04249362h, -0.002215835h)) * a02;
    r1 += half4x4(half4(-0.3043934h, -0.1988107h, -0.03397556h, -0.02833165h), half4(-0.03065612h, 0.1171079h, 0.04483018h, -0.2239835h), half4(0.07328598h, 0.03796601h, 0.0119716h, -0.108591h), half4(-0.8561573h, 0.06658331h, -0.03633225h, 0.02842376h)) * a12;
    r1 += half4x4(half4(-0.2225317h, 0.2987234h, 0.02979639h, 0.1873581h), half4(-0.365046h, -0.1092477h, -0.03196765h, 0.003292626h), half4(0.1322644h, -0.2903273h, -0.0480996h, -0.08884987h), half4(-0.6015773h, 0.02739319h, -0.02651059h, 0.0502906h)) * a22;
    r1 += half4x4(half4(-0.1918906h, -0.6435169h, 0.02040456h, -0.03777987h), half4(0.2048655h, -0.3595316h, 0.009580195h, -0.1995833h), half4(0.156028h, -0.2633965h, 0.02243716h, 0.1038056h), half4(0.004580845h, 0.008491625h, -0.02124239h, -0.008548908h)) * b00;
    r1 += half4x4(half4(0.7561228h, 0.5362763h, 0.04380743h, 0.2884431h), half4(0.305058h, 0.05892967h, 0.002823358h, -0.08162143h), half4(0.1789443h, -0.2510045h, -0.04749256h, 0.510974h), half4(-0.3025955h, -0.3210212h, -0.01966035h, -0.3608742h)) * b10;
    r1 += half4x4(half4(0.2396415h, -0.2054462h, 0.06149946h, 0.1234293h), half4(0.1490034h, -0.04580654h, 0.002227408h, -0.06664687h), half4(-0.0827246h, 0.06864381h, -0.005507921h, 0.06643324h), half4(-0.201948h, -0.05432103h, -0.02764087h, -0.06827883h)) * b20;
    r1 += half4x4(half4(0.3185493h, 0.2976729h, 0.1120545h, -0.02702341h), half4(0.5898951h, -1.155455h, 0.07925074h, -0.1865921h), half4(-0.1598686h, -0.1345926h, -0.03242155h, -0.07311495h), half4(0.108219h, -0.1349773h, -0.005395035h, -0.01176474h)) * b01;
    r1 += half4x4(half4(0.09059548h, -0.6289876h, -0.111051h, -0.1590142h), half4(0.8972086h, 0.03071088h, 0.05741496h, -0.3221267h), half4(0.7655508h, 0.498734h, 1.160025h, -0.625592h), half4(-0.4370614h, -0.3224875h, 0.02288363h, -0.03036511h)) * b11;
    r1 += half4x4(half4(-1.674736h, -0.424938h, -0.1939995h, 0.2880371h), half4(0.2890916h, -0.003789429h, 0.03301314h, -0.09435599h), half4(-0.1417237h, -0.04276944h, -0.04433611h, -0.01514049h), half4(-0.1582715h, 0.005813689h, 0.01204628h, 0.008021858h)) * b21;
    r1 += half4x4(half4(0.2160394h, 0.317261h, 0.006302204h, -0.2630427h), half4(0.5835963h, 0.287147h, 0.1303469h, -0.1202136h), half4(-0.3998118h, 0.03835486h, -0.05193303h, 0.04696084h), half4(-0.1639383h, 0.01032087h, -0.01355664h, 0.06522141h)) * b02;
    r1 += half4x4(half4(-0.7998822h, -0.1128399h, 0.01869969h, -0.1189871h), half4(0.8919273h, 0.3146155h, 0.07163331h, -0.1119911h), half4(-0.1914615h, 0.1668814h, -0.02997711h, 0.09440143h), half4(-0.2224837h, 0.1434185h, -0.02054549h, -0.08197274h)) * b12;
    r1 += half4x4(half4(-0.9175401h, 0.1247307h, -0.08384024h, -0.2922839h), half4(0.2997357h, 0.07947229h, 0.006338723h, -0.06594002h), half4(0.0882454h, -0.02792811h, 0.04105911h, -0.1385037h), half4(-0.08267441h, -0.1595859h, -0.01171632h, -0.01030071h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(0.4316229h, -0.8756732h, 1.025521h, -0.2612167h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_2(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(0.169811h, -0.05645208h, -0.5607288h, -0.1077015h);
    r0 += half4x4(half4(-0.3085988h, -0.06423347h, 0.4698708h, 0.02059313h), half4(-0.0252539h, 0.05284683h, -0.2906167h, -0.1318192h), half4(-0.1151927h, 0.0258814h, 0.07589179h, -0.03459281h), half4(-0.1585792h, -0.07250119h, 0.032462h, 0.02130138h)) * a00;
    r0 += half4x4(half4(0.02351413h, 0.07803399h, 0.03139593h, 0.02962418h), half4(0.3286603h, 0.06260832h, 0.1276302h, -0.05471027h), half4(-0.06789133h, -0.01112418h, 0.1373464h, 0.01796885h), half4(-0.02694658h, 0.05254187h, -0.05367419h, -0.01031186h)) * a10;
    r0 += half4x4(half4(0.03144621h, -0.1314611h, -0.09425318h, 0.001296487h), half4(0.07061309h, -0.06897241h, -0.1079047h, 0.1290168h), half4(-0.05715868h, -0.04719781h, 0.0805583h, -0.02318837h), half4(-0.04563919h, 0.04756157h, -0.02114129h, -0.01713752h)) * a20;
    r0 += half4x4(half4(-0.1980893h, 0.005345882h, 0.4284386h, -0.005930312h), half4(-0.1347147h, 0.254295h, -0.4239024h, -0.3051599h), half4(-0.248018h, 0.01912912h, 0.2364009h, 0.03387618h), half4(-0.1385915h, -0.1834811h, 0.3648393h, 0.2243748h)) * a01;
    r0 += half4x4(half4(0.0740267h, -0.1383694h, 0.3153323h, 0.04942807h), half4(0.5791523h, -0.09137929h, 0.4816179h, -0.143949h), half4(-0.9280989h, 0.1137826h, 0.3862961h, -0.04271494h), half4(1.130323h, 0.06780209h, -0.263868h, -0.00333333h)) * a11;
    r0 += half4x4(half4(-0.04913217h, -0.1178044h, -0.01712177h, 0.02379419h), half4(0.07473717h, 0.318358h, 0.1111607h, 0.008164623h), half4(0.08829622h, -0.2382585h, 0.07419389h, 0.04310964h), half4(0.4190266h, -0.05596691h, 0.09158881h, -0.005660458h)) * a21;
    r0 += half4x4(half4(-0.08464486h, 0.06483433h, -0.03887158h, 0.1527132h), half4(0.119689h, -0.1179482h, 0.2152445h, 0.4706842h), half4(-0.04671811h, 0.0219803h, 0.09092972h, 0.02587164h), half4(0.06289467h, -0.0415657h, -0.0224694h, -0.1247849h)) * a02;
    r0 += half4x4(half4(0.01183119h, -0.001982571h, 0.1629575h, 0.07890571h), half4(0.004972181h, -0.0001021977h, 0.006997383h, -0.7040827h), half4(0.13191h, 0.04629878h, 0.1890429h, 0.4095105h), half4(0.1083508h, 0.02959115h, -0.06752759h, 0.2631904h)) * a12;
    r0 += half4x4(half4(0.05053776h, -0.02885448h, 0.02908335h, 0.1154465h), half4(-0.00909527h, 0.01171254h, -0.04174809h, -0.1938664h), half4(-0.1031283h, -0.05043296h, 0.07587417h, 0.04535984h), half4(0.04415381h, 0.05038662h, 0.02498308h, -0.2116428h)) * a22;
    r0 += half4x4(half4(-0.02758518h, -0.01430859h, -0.2311183h, 0.001893451h), half4(-0.05315074h, -0.03036399h, 0.02191516h, 0.006986979h), half4(0.1718519h, -0.05159388h, -0.08225862h, 0.134516h), half4(-0.01339255h, -0.02994696h, 0.09620221h, -0.08420485h)) * b00;
    r0 += half4x4(half4(0.1798154h, -0.03088249h, -0.07985265h, -0.1397754h), half4(-0.02427123h, 0.02255131h, 0.02208486h, 0.04040769h), half4(-0.2963305h, -0.1330556h, 0.3296941h, 0.2391051h), half4(0.1739942h, -0.05261655h, -0.08307309h, -0.01292314h)) * b10;
    r0 += half4x4(half4(0.03231971h, 0.06374702h, -0.03882427h, 0.04128161h), half4(0.0647938h, -0.007806393h, -0.03939804h, 0.042329h), half4(-0.2376735h, 0.2395737h, 0.1156942h, 0.1100793h), half4(-0.02581822h, 0.01521643h, -0.01595393h, -0.1090898h)) * b20;
    r0 += half4x4(half4(0.4175619h, 0.08177495h, -0.4420449h, 0.0293481h), half4(-0.08003511h, -0.0136954h, 0.09311506h, 0.0347397h), half4(-0.08594513h, -0.1366138h, 0.4928511h, 0.1544928h), half4(-0.1179924h, 0.04809884h, 0.3058434h, -0.09429015h)) * b01;
    r0 += half4x4(half4(0.2695692h, -0.08536809h, -0.05973557h, -0.0003421129h), half4(-0.06712722h, 0.07131325h, -0.1925571h, -0.1089645h), half4(0.5614702h, -0.7432703h, -1.571445h, 0.8663563h), half4(-0.0606592h, -0.208731h, -0.06531433h, 0.5793723h)) * b11;
    r0 += half4x4(half4(0.02231962h, 0.2153559h, -0.05613939h, -0.02361604h), half4(0.1208818h, -0.06509017h, 0.0806747h, -0.0166895h), half4(-0.02613888h, 0.9789023h, 0.3451204h, -0.002274561h), half4(-0.09407087h, 0.3649842h, 0.1499472h, -0.1378877h)) * b21;
    r0 += half4x4(half4(0.01156038h, -0.07497393h, -0.1856574h, -0.1383082h), half4(-0.03386986h, 0.002601262h, 0.06769898h, 0.01261971h), half4(-0.2450919h, -0.04959332h, 0.3249325h, -0.07296403h), half4(0.01897074h, 0.1502848h, -0.3919852h, 0.04840215h)) * b02;
    r0 += half4x4(half4(-0.1311155h, -0.02173588h, -0.2942459h, -0.2104732h), half4(-0.07397269h, 0.02178251h, 0.04048777h, 0.003417818h), half4(0.07615802h, -0.2392155h, 0.2761827h, -1.174013h), half4(-0.2889736h, 0.3365706h, -0.4424348h, 0.2256331h)) * b12;
    r0 += half4x4(half4(0.01660986h, 0.01217674h, -0.1335741h, -0.0618327h), half4(-0.008800453h, -0.03320628h, 0.1187007h, -0.01441338h), half4(-0.1397526h, 0.1201111h, 0.03298141h, -0.1695953h), half4(0.1850624h, -0.1418661h, -0.1092947h, -0.1245913h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.5723468h, -0.972734h, -0.2075867h, -0.4350257h) * min(r0, half4(0.0h));
    half4 r1 = half4(-0.4457132h, -0.7987977h, -0.1301227h, -1.230693h);
    r1 += half4x4(half4(0.1550489h, -0.7768086h, 0.05176898h, 0.1121072h), half4(-0.4421039h, 0.669615h, 0.02570586h, -0.01442682h), half4(0.07049005h, 0.09541251h, -0.0009616326h, 0.04865474h), half4(0.2049963h, -0.2095937h, 0.03372827h, 0.1106416h)) * a00;
    r1 += half4x4(half4(0.2264342h, 0.06417481h, 0.04123702h, 0.01211095h), half4(-0.07372297h, 0.06979836h, 0.002365812h, 0.06331202h), half4(-0.03283719h, -0.04062209h, 0.005497358h, 0.06511639h), half4(0.1328123h, -0.2252786h, 0.003771695h, -0.05186013h)) * a10;
    r1 += half4x4(half4(-0.1181341h, -0.03148052h, 0.01515954h, 0.1426214h), half4(0.02808351h, -0.1460841h, 0.0168379h, 0.05287411h), half4(-0.02595924h, 0.03104048h, -0.008322527h, 0.05192819h), half4(0.02975948h, 0.2385168h, 0.02593768h, 0.1489148h)) * a20;
    r1 += half4x4(half4(0.03909333h, 0.1886221h, 0.04929873h, 0.01489999h), half4(-0.5205693h, 0.1620511h, -0.0486737h, -0.06598788h), half4(0.1715562h, 0.1803787h, 0.0408741h, -0.004705055h), half4(0.3258223h, -0.2012444h, 0.06452899h, 0.1017605h)) * a01;
    r1 += half4x4(half4(-0.1826462h, 0.4882494h, 0.007342064h, 0.5639026h), half4(0.8495086h, -0.04102417h, -0.02072571h, 0.1026899h), half4(-0.2818508h, 0.6147667h, -0.09591158h, 0.3985047h), half4(-0.6949536h, -0.3386738h, 0.007898901h, 0.04876453h)) * a11;
    r1 += half4x4(half4(-0.03805059h, 0.01778698h, 0.01111905h, 0.02615051h), half4(0.05347341h, -0.2200205h, -0.04427533h, 0.1308561h), half4(-0.005940728h, 0.2961569h, 0.02561111h, 0.02943356h), half4(-0.0222144h, -0.2025001h, 0.002117416h, 0.1590224h)) * a21;
    r1 += half4x4(half4(-0.08401364h, -0.1206422h, 0.005597722h, 0.03875819h), half4(-0.02539971h, -0.1576148h, 0.008088224h, 0.009799188h), half4(-0.02049023h, -0.04180635h, 0.01181234h, 0.05987072h), half4(0.1478417h, -0.01945874h, 0.006690631h, 0.1039528h)) * a02;
    r1 += half4x4(half4(-0.1178982h, -0.06406427h, -0.01875002h, 0.0860736h), half4(0.3506442h, -0.2444674h, 0.02084883h, -0.04546015h), half4(-0.0204439h, 0.1951814h, 0.02633501h, 0.1581585h), half4(-0.2147691h, -0.02612498h, -0.04926126h, 0.1958388h)) * a12;
    r1 += half4x4(half4(0.02117871h, -0.2080932h, 0.01539087h, 0.05312784h), half4(-0.1034589h, -0.4637885h, -0.02706033h, -0.01039159h), half4(-0.0334676h, 0.1852327h, -0.02763667h, 0.1529996h), half4(0.03616658h, 0.05842989h, 0.009503866h, 0.08116303h)) * a22;
    r1 += half4x4(half4(-0.0102497h, 0.07200467h, -0.01531619h, -0.05142322h), half4(-0.06937376h, 0.0688967h, -0.003128382h, 0.02785945h), half4(-0.07093646h, 0.09224849h, -0.0003665577h, -0.03322652h), half4(-0.06326544h, -0.01859885h, 0.01276736h, 0.01889196h)) * b00;
    r1 += half4x4(half4(-0.1478059h, 0.1998544h, -0.03967882h, -0.2098651h), half4(-0.1881449h, 0.1460505h, -0.0003710264h, -0.007221499h), half4(0.02410183h, -0.5636242h, 0.03488801h, 0.05546004h), half4(0.06802528h, -0.01591345h, -0.03301945h, 0.01995991h)) * b10;
    r1 += half4x4(half4(0.005733499h, -0.2574606h, -0.005658647h, -0.0317784h), half4(-0.08270714h, 0.1979473h, -0.000183941h, 0.03263358h), half4(-0.09666982h, 0.1791508h, -0.001289471h, 0.06013479h), half4(-0.04985613h, 0.07206393h, -0.02505587h, -0.0003936387h)) * b20;
    r1 += half4x4(half4(-0.09321762h, -0.1328432h, -0.06477147h, -0.1599537h), half4(-0.06734756h, -0.01129687h, 0.003655058h, 0.002597058h), half4(0.07628237h, -0.5076698h, -0.008745163h, 0.08609493h), half4(-0.08086966h, -0.07276994h, -0.00142873h, 0.05632962h)) * b01;
    r1 += half4x4(half4(0.4238473h, -0.5475745h, -0.0344197h, -0.1598484h), half4(-0.400848h, 0.2481714h, -0.0253191h, -0.0423253h), half4(-0.1737889h, 0.391621h, 1.218813h, -0.7636703h), half4(0.3787225h, -0.4658988h, 0.01770641h, 0.3285019h)) * b11;
    r1 += half4x4(half4(-0.04066231h, -0.4395773h, -0.03217923h, -0.2268415h), half4(-0.2163371h, -0.007744269h, -0.01005737h, 0.05186677h), half4(-0.03224979h, 0.4195552h, -0.1208104h, 0.4392658h), half4(0.1302853h, -0.03405602h, -0.02824297h, -0.07538287h)) * b21;
    r1 += half4x4(half4(0.03940806h, -0.1058142h, -0.0143221h, -0.0945493h), half4(-0.05119734h, 0.1441392h, 0.002128935h, 0.0122577h), half4(0.0411217h, 0.1289654h, 0.002607809h, 0.0008094669h), half4(-0.1461504h, -0.06065619h, 0.0008163505h, -0.09481248h)) * b02;
    r1 += half4x4(half4(0.001286382h, -0.4241329h, 0.01352375h, -0.4056611h), half4(-0.1268631h, 0.1326703h, 0.0005490507h, 0.04705518h), half4(0.2366477h, 0.4385542h, -0.1430342h, 0.4353906h), half4(-0.8509535h, -0.4902685h, -0.008375254h, -0.184575h)) * b12;
    r1 += half4x4(half4(0.1015944h, 0.05450538h, 0.02735755h, -0.07860102h), half4(-0.0535186h, 0.2124553h, -0.0008684485h, 0.1121216h), half4(0.03582816h, -0.258367h, 0.04292928h, -0.119634h), half4(-0.1267991h, 0.3349368h, 0.02147692h, -0.005892342h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(0.5506899h, 0.02293041h, 0.959382h, 1.186591h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_3(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(0.0150196h, -0.1240243h, 0.3497681h, -1.466998h);
    r0 += half4x4(half4(-0.06425181h, -0.009740192h, 0.01812097h, -0.08255008h), half4(-0.1196487h, -0.0001801981h, -0.06931482h, -0.3760938h), half4(-0.1873661h, -0.01554673h, 0.1911978h, -0.2287207h), half4(-0.07946521h, 0.003537375h, -0.001694538h, -0.3220282h)) * a00;
    r0 += half4x4(half4(0.1343524h, -0.04115366h, 0.08068091h, -0.02478279h), half4(-0.1651605h, 0.02790489h, -0.09017429h, -0.3455305h), half4(-0.3246225h, 0.081944h, -0.09106174h, -0.1980389h), half4(-0.4232723h, 0.0863779h, -0.234144h, -0.8629507h)) * a10;
    r0 += half4x4(half4(-0.2025905h, -0.003932928h, -0.1825485h, 0.02759643h), half4(-0.0407818h, 0.09692666h, -0.04111116h, -0.04328701h), half4(-0.2228869h, 0.06888687h, -0.1756498h, 0.1838999h), half4(0.05113029h, 0.06595293h, 0.02076162h, -0.315772h)) * a20;
    r0 += half4x4(half4(-0.2861642h, -0.005777033h, -0.3479098h, -0.08939222h), half4(0.04157716h, 0.03180623h, -0.2460305h, -0.1609568h), half4(-0.1549354h, -0.06164491h, 0.2349495h, 0.1068595h), half4(-0.06944628h, -0.01318h, 0.0379519h, -0.09555513h)) * a01;
    r0 += half4x4(half4(0.3294876h, -0.1071612h, 0.4146178h, -0.1438112h), half4(-0.1015744h, 0.4939016h, -0.3032546h, -0.6161427h), half4(-0.2635146h, -0.05898687h, -0.1357131h, 0.4880324h), half4(-0.2145263h, 0.02603935h, -0.4832213h, 0.1561095h)) * a11;
    r0 += half4x4(half4(0.02132022h, -0.1930126h, 0.1096175h, 0.255797h), half4(0.02698738h, 0.2072174h, 0.01530113h, 0.02796928h), half4(-0.08806357h, -0.007368219h, -0.1870192h, 0.7150539h), half4(0.02542706h, 0.1213672h, -0.05804544h, -0.2441147h)) * a21;
    r0 += half4x4(half4(-0.09787531h, 0.0245627h, -0.1430714h, -0.1644347h), half4(0.08518131h, 0.01596044h, 0.0672448h, -0.0317176h), half4(-0.01484695h, -0.0720166h, 0.03110761h, 0.04204886h), half4(0.1126741h, 0.03546639h, 0.03997365h, -0.03392851h)) * a02;
    r0 += half4x4(half4(-0.01521102h, -0.06511011h, -0.01920837h, 0.06452326h), half4(0.08264419h, 0.08299188h, -0.06815114h, 0.01147193h), half4(0.1043969h, -0.05824473h, 0.05962019h, 0.1325377h), half4(0.09112457h, -0.03425671h, -0.02180188h, 0.04447153h)) * a12;
    r0 += half4x4(half4(-0.04319473h, -0.01454367h, 0.0130439h, 0.01735549h), half4(0.01527592h, 0.05915271h, -0.04032603h, -0.04652232h), half4(0.02906584h, 0.01794361h, -0.1295725h, 0.5546428h), half4(0.04087562h, 0.01911591h, -0.05488624h, -0.04639365h)) * a22;
    r0 += half4x4(half4(0.1573352h, 0.03943462h, -0.1830628h, -0.1467478h), half4(-0.3369761h, 0.05376115h, 0.0775243h, -0.6401091h), half4(-0.1122349h, -0.01317633h, 0.1578672h, -0.1358295h), half4(-0.1947673h, -0.04095923h, -0.0299464h, -0.1918056h)) * b00;
    r0 += half4x4(half4(-0.09441908h, 0.08979482h, 0.195708h, -1.066078h), half4(-0.5766175h, 0.08166266h, -0.3635519h, -0.7231987h), half4(-0.1853306h, 0.1059521h, 0.09637226h, -0.09649092h), half4(0.09521903h, -0.07520219h, 0.2993299h, 0.2338807h)) * b10;
    r0 += half4x4(half4(0.08759356h, -0.0185427h, -0.1060782h, -0.2235005h), half4(-0.2554576h, 0.03804227h, -0.08523834h, -0.1659136h), half4(0.04519084h, 0.2182824h, 0.05815072h, 0.3418564h), half4(0.08977628h, -0.03605295h, 0.05734399h, 0.1755642h)) * b20;
    r0 += half4x4(half4(-0.1790539h, 0.08782005h, -0.129244h, -0.2056229h), half4(-0.6753934h, 0.04281251h, -0.3638873h, -0.3024705h), half4(-0.1488619h, -0.02392457h, 0.4888651h, -0.04914938h), half4(0.04305668h, 0.1283217h, 0.2407336h, -0.2723931h)) * b01;
    r0 += half4x4(half4(-0.9501172h, 0.01532812h, -0.785052h, 0.5109572h), half4(0.06704085h, -0.05954243h, -0.4142401h, -0.03502075h), half4(0.604565h, -0.5380679h, -0.7733851h, -0.5470341h), half4(-0.4429242h, -0.3500153h, -0.0677887h, -0.8216153h)) * b11;
    r0 += half4x4(half4(0.1803806h, -0.03630821h, 0.4741263h, 0.1220321h), half4(-0.04577728h, 0.2112497h, 0.2024666h, 0.157048h), half4(-0.001078852h, 0.4030195h, -0.05911097h, 0.3345379h), half4(0.1928721h, 0.1810913h, -0.04398314h, -0.1061997h)) * b21;
    r0 += half4x4(half4(0.01102693h, 0.06547774h, -0.2092509h, -0.36825h), half4(-0.1770065h, 0.01047942h, -0.08058573h, -0.05018434h), half4(0.1045304h, -0.1172324h, 0.3696483h, 0.07538592h), half4(0.09499774h, 0.06135893h, 0.363526h, 0.1769603h)) * b02;
    r0 += half4x4(half4(0.2219412h, 0.02755726h, 0.2014475h, -0.2901941h), half4(0.03446823h, 0.01033834h, -0.1044627h, 0.1336997h), half4(-0.1322647h, -0.210688h, -0.09325518h, 0.02806028h), half4(-0.01861209h, -0.0409743h, 0.06422617h, 0.03545034h)) * b12;
    r0 += half4x4(half4(0.02202835h, 0.05417671h, -0.2052061h, -0.3224705h), half4(-0.074425h, -0.04307634h, 0.008664192h, 0.01294104h), half4(-0.1518622h, 0.168368h, -0.1716826h, 0.1101616h), half4(0.1285191h, 0.08397325h, -0.0797556h, -0.03539115h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.6289835h, -1.581514h, -0.2034747h, 0.3611539h) * min(r0, half4(0.0h));
    half4 r1 = half4(0.7313194h, -0.244826h, -0.1255969h, 0.1096304h);
    r1 += half4x4(half4(0.04215473h, 0.07748789h, -0.02692994h, -0.04533888h), half4(0.08328343h, -0.0901687h, 0.01324708h, -0.1120756h), half4(0.08869375h, 0.07900055h, 0.006338398h, -0.1033991h), half4(0.01164991h, -0.01900601h, 0.000244539h, -0.08851299h)) * a00;
    r1 += half4x4(half4(-0.07247274h, 0.02305495h, -0.008733042h, -0.033758h), half4(0.07702616h, -0.05626931h, 0.004816291h, -0.1253168h), half4(0.1677042h, 0.1444298h, 0.007213507h, -0.1204015h), half4(0.02218087h, -0.007140426h, 0.02753403h, -0.1508581h)) * a10;
    r1 += half4x4(half4(0.02205616h, 0.06813592h, -0.01537558h, -0.01767277h), half4(0.03662502h, -0.01687442h, -0.01009517h, -0.04125781h), half4(0.1175259h, 0.08915287h, 0.01479032h, 0.05224062h), half4(0.05186958h, -0.1183204h, 0.01050842h, -0.01734601h)) * a20;
    r1 += half4x4(half4(0.1256422h, -0.1012963h, -0.01064091h, -0.1647481h), half4(-0.1976991h, 0.07363982h, 0.02074901h, 0.01652607h), half4(0.139112h, 0.01520213h, 0.01381629h, -0.0150706h), half4(-0.005414448h, -0.08162052h, 0.004455052h, 0.01766575h)) * a01;
    r1 += half4x4(half4(0.3334938h, -0.02348711h, 0.03725772h, -0.07755417h), half4(-0.09468084h, -0.06049528h, 0.08766139h, 0.3491004h), half4(0.1389203h, 0.05768098h, -0.01017937h, 0.0730694h), half4(-0.29626h, -0.4509718h, 0.01003485h, 0.1173899h)) * a11;
    r1 += half4x4(half4(-0.02786482h, -0.07562652h, -0.02222093h, -0.1840067h), half4(0.004607895h, 0.009529317h, -0.002060523h, 0.0803873h), half4(-0.01118671h, 0.1317821h, -0.01228391h, 0.05711893h), half4(0.002328603h, -0.07249095h, 0.0121038h, 0.07688227h)) * a21;
    r1 += half4x4(half4(0.1256728h, 0.03587215h, 0.002747262h, -0.07498832h), half4(-0.1873573h, -0.2723308h, -0.01983505h, -0.0128541h), half4(0.05534418h, 0.01911644h, 0.002367218h, -0.02150031h), half4(-0.10498h, -0.356281h, -0.009721708h, 0.03253989h)) * a02;
    r1 += half4x4(half4(0.1908007h, -0.07131886h, 0.0408822h, 0.001611439h), half4(-0.1826215h, -0.589276h, -0.01865848h, 0.04170838h), half4(-0.07290264h, -0.1850424h, -0.001487593h, 0.06245644h), half4(-0.09791099h, -0.4341514h, -0.01674431h, 0.01098229h)) * a12;
    r1 += half4x4(half4(0.02885756h, 0.177489h, 0.0004649781h, -0.008462582h), half4(-0.03566904h, -0.07723381h, -0.02052564h, -0.001033192h), half4(-0.08561107h, 0.06543143h, -0.01687578h, -0.04551224h), half4(-0.05730827h, -0.1685369h, -0.02331571h, -0.009867108h)) * a22;
    r1 += half4x4(half4(-0.05995254h, -0.2890047h, 0.00237165h, -0.005120997h), half4(0.09074806h, 0.09398968h, -0.03414432h, -0.2695889h), half4(0.06158852h, 0.08957513h, -0.03607548h, -0.1531451h), half4(0.141433h, 0.1498971h, -0.03097424h, -0.2120106h)) * b00;
    r1 += half4x4(half4(-0.04830774h, -0.2528081h, -0.03140479h, -0.394205h), half4(0.1541833h, 0.1120469h, -0.006044154h, -0.2170115h), half4(0.1215412h, 0.2235647h, 0.01116332h, -0.2013617h), half4(0.03673438h, 0.1644084h, -0.04119198h, -0.1179591h)) * b10;
    r1 += half4x4(half4(0.03559711h, -0.1839631h, 0.01682612h, 0.08124813h), half4(0.1103664h, 0.08071368h, 0.001625943h, -0.09466349h), half4(0.04634279h, 0.08088309h, 0.01944963h, 0.03645703h), half4(0.02348713h, 0.1772446h, -0.03874798h, -0.05908541h)) * b20;
    r1 += half4x4(half4(0.1011618h, 0.2744412h, 0.04622996h, -0.08802644h), half4(0.2062189h, -0.2379613h, 0.009123223h, -0.2539825h), half4(0.09406433h, 0.09857605h, 0.01569873h, -0.06135891h), half4(0.1286336h, -0.06578328h, -0.01791785h, -0.008176391h)) * b01;
    r1 += half4x4(half4(0.8554241h, -0.3030611h, -0.01544885h, 0.04947015h), half4(-0.01311591h, -0.1869198h, 0.05427095h, 0.228118h), half4(-0.03094892h, -0.03394329h, 0.9826091h, 0.02564368h), half4(0.3127592h, -0.2701186h, 0.07836267h, 0.3091277h)) * b11;
    r1 += half4x4(half4(0.1113506h, -0.1229213h, 0.01735604h, -0.1567775h), half4(-0.01869111h, 0.02771437h, 0.005216513h, -0.0545635h), half4(0.03979523h, 0.4648483h, 0.03149647h, 0.2939595h), half4(0.1827938h, 0.3142563h, 0.02602491h, 0.09704319h)) * b21;
    r1 += half4x4(half4(-0.1000062h, -0.2393652h, 0.0001585937h, 0.06407041h), half4(-0.1359892h, -0.4649401h, -0.02728828h, -0.1544786h), half4(-0.09133068h, -0.1071159h, 0.03045464h, 0.01959073h), half4(-0.1135687h, 0.04257229h, -0.009086595h, 0.002587574h)) * b02;
    r1 += half4x4(half4(0.03653513h, -0.3610146h, -0.02186799h, 0.0851881h), half4(-0.1605341h, -0.576823h, -0.01019694h, -0.05519602h), half4(-0.1294635h, -0.8967519h, 0.03470811h, -0.003475506h), half4(-0.07627317h, -0.3502282h, -0.009877029h, -0.03613801h)) * b12;
    r1 += half4x4(half4(0.09966863h, -0.1331572h, 0.02516716h, 0.006354347h), half4(0.01146505h, 0.007170164h, 0.00307344h, -0.1390242h), half4(-0.139322h, 0.1618279h, -0.04785269h, 0.02286954h), half4(-0.004017246h, 0.1082639h, 0.004848323h, 0.1161573h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(0.6418547h, 0.02491556h, 1.001557h, 1.29936h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_4(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(-0.15807h, -0.2794585h, 0.2942697h, -0.4345301h);
    r0 += half4x4(half4(0.1576004h, 0.2335243h, -0.04817844h, 0.04845198h), half4(-0.09826381h, -0.09800813h, -0.02486972h, -0.007861991h), half4(-0.00625447h, -0.07973809h, 0.1166777h, -0.0620323h), half4(-0.1795716h, -0.06546371h, 0.1510426h, -0.1783228h)) * a00;
    r0 += half4x4(half4(0.2604703h, 0.1823134h, -0.3033697h, 0.1190407h), half4(0.008066804h, -0.1060136h, 0.03177158h, -0.07813225h), half4(0.07286207h, -0.1935335h, 0.2764164h, -0.07441722h), half4(-0.2566753h, -0.2297538h, 0.3464317h, -0.1634658h)) * a10;
    r0 += half4x4(half4(0.1680513h, -0.03895419h, -0.1149288h, 0.006663749h), half4(0.08978161h, -0.05722915h, 0.0572501h, 0.07680001h), half4(0.08312782h, -0.4411882h, 0.2886912h, 0.05160154h), half4(-0.06901055h, 0.03509741h, 0.1356685h, 0.06473479h)) * a20;
    r0 += half4x4(half4(0.1581281h, -0.09292093h, -0.2482638h, -0.3113768h), half4(0.1015601h, -0.1319129h, -0.2352098h, 0.2039981h), half4(0.06620579h, 0.006951752h, -0.09556787h, -0.05319583h), half4(-0.2208355h, -0.2581328h, 0.2457673h, 0.00965964h)) * a01;
    r0 += half4x4(half4(0.2302331h, -0.9114558h, 0.6777296h, -0.4024986h), half4(-0.2322309h, -0.1339065h, -0.01407928h, -0.1674975h), half4(0.1437171h, -0.03441939h, -0.01703298h, -0.06369259h), half4(0.1192614h, -0.2994145h, 0.4531341h, 0.1667502h)) * a11;
    r0 += half4x4(half4(0.198626h, -0.1397276h, 0.043368h, 0.04697825h), half4(0.05698687h, -0.111183h, 0.06437247h, 0.04100884h), half4(-0.05362006h, -0.6247585h, 0.3891773h, -0.1099891h), half4(-0.08893724h, 0.03402079h, 0.1163301h, -0.07487163h)) * a21;
    r0 += half4x4(half4(0.07657128h, -0.1918917h, -0.001638737h, -0.06223802h), half4(0.01915889h, 0.1093526h, 0.06407362h, -0.07313656h), half4(-0.03386793h, -0.02005924h, 0.05494959h, 0.03495883h), half4(-0.236724h, -0.02891662h, 0.1484399h, -0.1127645h)) * a02;
    r0 += half4x4(half4(0.002473358h, -0.2400387h, -0.001488846h, 0.04474845h), half4(0.1120013h, -0.04574943h, -0.06877627h, -0.1517507h), half4(-0.08893961h, -0.2733451h, 0.1366997h, 0.004201938h), half4(-0.1627884h, 0.263339h, 0.1050579h, -0.07118099h)) * a12;
    r0 += half4x4(half4(0.03960204h, -0.1947905h, 0.06398395h, -0.009467319h), half4(-0.02168679h, 0.05372968h, -0.009040606h, -0.0001565678h), half4(-0.1178552h, -0.3710956h, 0.2465665h, -0.08305075h), half4(-0.1324005h, 0.03795353h, 0.09272537h, -0.00628755h)) * a22;
    r0 += half4x4(half4(0.01616311h, 0.208197h, 0.09543293h, 0.1213745h), half4(-0.1333458h, -0.6448931h, 0.07963543h, 0.0114284h), half4(-0.1107746h, 0.03030136h, -0.07802678h, 0.02141461h), half4(-0.0006786003h, 0.00200672h, -0.03862186h, 0.1356735h)) * b00;
    r0 += half4x4(half4(0.149691h, 0.4189943h, -0.4544004h, 0.2980545h), half4(0.3377092h, 0.3347429h, -0.01264681h, -0.06852178h), half4(-0.07412291h, 0.1826274h, 0.3329199h, -0.001308683h), half4(0.0819677h, 0.1265872h, -0.158805h, 0.1417667h)) * b10;
    r0 += half4x4(half4(0.0475014h, 0.1602743h, -0.1111101h, -0.04907212h), half4(0.00623028h, -0.194249h, 0.07373236h, 0.04295442h), half4(-0.03186524h, 0.1901562h, 0.1563238h, -0.06782389h), half4(-0.0554449h, 0.1231061h, -0.07695568h, -0.03044271h)) * b20;
    r0 += half4x4(half4(0.1012443h, 0.09710556h, 0.006137916h, -0.08184467h), half4(-0.1369897h, -0.3709015h, 0.1074057h, 0.2070227h), half4(-0.3449026h, 0.2500015h, 0.2815352h, 0.06135555h), half4(-0.0448301h, 0.3296494h, 0.2007659h, 0.1213422h)) * b01;
    r0 += half4x4(half4(0.5575721h, 0.3242739h, 0.1281529h, -0.5453658h), half4(-0.18985h, -0.4753688h, 0.248287h, 0.1288611h), half4(1.046744h, -0.3867183h, -1.545836h, 0.3985663h), half4(-0.08201982h, 0.4254831h, -0.8051233h, 0.2973207h)) * b11;
    r0 += half4x4(half4(-0.2070101h, 0.03091956h, -0.0132575h, -0.05200948h), half4(-0.06903181h, -0.6054116h, 0.2205039h, -0.02526857h), half4(0.07707298h, 0.05074067h, 0.4193735h, 0.1545049h), half4(-0.1002186h, 0.332675h, -0.04478546h, -0.05707015h)) * b21;
    r0 += half4x4(half4(0.04205204h, 0.06628696h, -0.03022927h, 0.07344273h), half4(-0.1404131h, -0.1803547h, 0.06522915h, -0.05429235h), half4(-0.08849113h, 0.07470722h, -0.05513737h, 0.06869377h), half4(0.1811486h, 0.2425453h, -0.07655711h, 0.1456122h)) * b02;
    r0 += half4x4(half4(0.04229503h, 0.01163421h, 0.02664556h, 0.04254106h), half4(-0.06372683h, -0.07303606h, 0.09286421h, 0.0106267h), half4(-0.4043656h, -0.2191645h, 0.2883779h, -0.588665h), half4(0.02019593h, 0.3612702h, -0.04681362h, 0.3468984h)) * b12;
    r0 += half4x4(half4(0.02488321h, 0.0009198268h, -0.004276236h, 0.03014309h), half4(-0.01512344h, -0.09553804h, 0.1299407h, -0.01761892h), half4(-0.05764076h, -0.09733766h, 0.1509582h, 0.009024261h), half4(0.001187462h, -0.1067058h, 0.02127755h, -0.01810446h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.1870593h, -0.1132786h, 0.08211491h, 0.2282604h) * min(r0, half4(0.0h));
    half4 r1 = half4(-0.08542608h, -0.03890914h, -0.2251572h, 0.2291663h);
    r1 += half4x4(half4(-0.04432972h, 0.07855687h, 0.005519354h, 0.02860952h), half4(0.007003021h, -0.03025031h, 0.01506321h, 0.03552115h), half4(0.1168955h, -0.04548989h, 0.00671073h, 0.005402249h), half4(0.09145448h, -0.1618102h, 0.02856387h, 0.05920433h)) * a00;
    r1 += half4x4(half4(0.05684923h, 0.1085868h, 0.00301477h, 0.1687114h), half4(0.08736045h, 0.07476975h, -0.01385646h, -0.09235985h), half4(0.1374302h, -0.09614979h, -0.002003365h, -0.02259855h), half4(0.02876903h, -0.006357863h, -0.01836077h, -0.1711735h)) * a10;
    r1 += half4x4(half4(0.1558055h, 0.0395769h, 0.007235034h, 0.09251945h), half4(-0.1101241h, -0.02266554h, 0.012999h, 0.01847065h), half4(0.1955662h, -0.006877584h, 0.0317625h, -0.01531758h), half4(-0.122689h, -0.03612791h, 0.007324176h, -0.02717296h)) * a20;
    r1 += half4x4(half4(-0.04165455h, -0.02622867h, 0.02014399h, 0.1481245h), half4(-0.0104576h, -0.04404473h, 0.00952407h, 0.01677402h), half4(0.03879387h, -0.0765712h, -0.005427385h, 0.07820101h), half4(0.006760802h, -0.03150396h, 0.02533754h, 0.08714349h)) * a01;
    r1 += half4x4(half4(-0.4283867h, 0.5515121h, -0.04586534h, -0.3887675h), half4(0.2887958h, 0.04903688h, -0.06873921h, -0.2548927h), half4(-0.03031917h, -0.0613052h, 0.006559485h, 0.1297747h), half4(0.2949955h, -0.1382756h, 0.1013235h, 0.1408693h)) * a11;
    r1 += half4x4(half4(-0.1390985h, 0.09761033h, 0.02721659h, 0.06278274h), half4(0.0779575h, 0.02212037h, 0.01336328h, -0.00210205h), half4(0.160277h, 0.002617265h, 0.004910033h, -0.1628167h), half4(0.06987604h, -0.09494215h, 0.01326333h, 0.01566091h)) * a21;
    r1 += half4x4(half4(0.0789908h, -0.01583541h, -0.02466844h, -0.01562116h), half4(0.1278346h, -0.07299409h, 0.008310378h, 0.04198825h), half4(-0.06346951h, -0.00238993h, 0.0h, -0.03882265h), half4(0.03430603h, -0.1462594h, -0.005278632h, 0.02079945h)) * a02;
    r1 += half4x4(half4(0.08776215h, 0.1381053h, -0.03377137h, -0.05948937h), half4(-0.04075948h, -0.04705943h, 0.01587431h, 0.0840726h), half4(-0.1863246h, -0.01714314h, -0.02110861h, -0.07049204h), half4(0.2874927h, -0.1466589h, 0.03262249h, 0.08125796h)) * a12;
    r1 += half4x4(half4(0.003341175h, 0.02413332h, 0.01210427h, 0.08136632h), half4(-0.1103027h, -0.02794013h, -0.006267244h, 0.004508311h), half4(0.2026198h, 0.02657529h, 0.04106422h, -0.003093621h), half4(0.0185439h, -0.02225161h, -0.008001366h, -0.03994699h)) * a22;
    r1 += half4x4(half4(0.02991949h, 0.1101775h, -0.04641016h, -0.1168876h), half4(-0.1977469h, 0.03789945h, 0.01213553h, 0.0h), half4(0.1111251h, -0.1381891h, -0.03196137h, 0.05444602h), half4(0.03881332h, 0.08916786h, -0.03950688h, -0.09301313h)) * b00;
    r1 += half4x4(half4(0.2402784h, -0.01271682h, 0.004597994h, 0.1558045h), half4(-0.03827313h, -0.3413952h, 0.03599392h, 0.1904183h), half4(-0.04149615h, -0.3808296h, 0.03126972h, 0.236199h), half4(-0.04234671h, -0.06772649h, -0.0005900202h, 0.05932796h)) * b10;
    r1 += half4x4(half4(-0.05051609h, 0.05391641h, -0.004523316h, -0.01392726h), half4(0.369776h, -0.02211034h, 0.009793396h, 0.03359554h), half4(-0.09478241h, -0.04809459h, 0.008222315h, 0.08577816h), half4(0.107591h, 0.02202143h, 0.006050464h, -0.03134329h)) * b20;
    r1 += half4x4(half4(-0.08288612h, 0.03144399h, -0.01080126h, 0.05673953h), half4(-0.3693248h, 0.0285463h, -0.0008198979h, -0.1251436h), half4(0.05604973h, 0.1138624h, 0.02572296h, -0.05144974h), half4(0.217381h, 0.0402593h, -0.04406431h, -0.2270346h)) * b01;
    r1 += half4x4(half4(-0.01123965h, 0.4670529h, 0.1133874h, 0.8879749h), half4(-0.5385926h, 0.08366036h, -0.06206015h, -0.3200442h), half4(-0.07182678h, 0.8393226h, 0.8803137h, -0.4431433h), half4(-0.1555755h, -0.2733764h, -0.04884984h, 0.486838h)) * b11;
    r1 += half4x4(half4(-0.1372542h, 0.1543586h, -0.01356898h, -0.2286999h), half4(-0.08445588h, -0.03895613h, 0.004227269h, -0.07099805h), half4(-0.07686763h, -0.2164718h, 0.05741649h, 0.09497245h), half4(0.02513453h, 0.03908985h, 0.02433265h, -0.02244727h)) * b21;
    r1 += half4x4(half4(-0.001953333h, -0.01711708h, -0.05263492h, -0.05958081h), half4(0.2264517h, 0.02106818h, 0.0415535h, 0.04062913h), half4(0.02241639h, -0.08662626h, -0.005431807h, 0.05899066h), half4(-0.04410167h, 0.1715794h, 0.03478839h, 0.06985353h)) * b02;
    r1 += half4x4(half4(-0.08467018h, 0.09168881h, -0.05930743h, -0.03930161h), half4(-0.05202485h, -0.03896328h, 0.03770147h, 0.03528889h), half4(0.3621038h, -0.07132512h, 0.09495017h, -0.0130366h), half4(-0.08195405h, 0.2135797h, -0.00513232h, -0.0717143h)) * b12;
    r1 += half4x4(half4(0.05094691h, 0.1428401h, -0.01713274h, -0.02809321h), half4(-0.123416h, -0.1011619h, 0.01178135h, 0.02799991h), half4(-0.2576364h, 0.007298775h, -0.005651429h, -0.01823958h), half4(0.1781289h, 0.01469877h, 0.02321864h, -0.05725102h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(-0.2163014h, 0.4872073h, 1.04323h, 1.378159h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_5(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(-0.1966676h, -1.678678h, -0.6812224h, 0.4289095h);
    r0 += half4x4(half4(-0.06783875h, 0.01331801h, 0.07914984h, 0.09373859h), half4(0.04637728h, -0.08822504h, -0.08073803h, 0.0619545h), half4(0.03659795h, -0.01890199h, 0.06313661h, -0.102716h), half4(0.2336373h, 0.03407993h, -0.08727881h, -0.07600851h)) * a00;
    r0 += half4x4(half4(-0.08811159h, 0.1632649h, -0.01628103h, 0.101554h), half4(-0.02099481h, -0.07730919h, -0.07493125h, 0.1541107h), half4(0.1383671h, -0.389497h, -0.3462263h, -0.1308809h), half4(0.202499h, -0.7816091h, -0.1379698h, -0.02979069h)) * a10;
    r0 += half4x4(half4(-0.08102564h, -0.122538h, -0.1169473h, 0.1449047h), half4(-0.05537712h, 0.07757631h, -0.1623006h, 0.01617495h), half4(-0.02286227h, 0.03484852h, -0.01889644h, -0.08483514h), half4(0.1236095h, -0.1824322h, -0.9477798h, -0.03604927h)) * a20;
    r0 += half4x4(half4(-0.2002681h, -0.02143494h, -0.1249246h, -0.02801152h), half4(0.03600477h, -0.006645414h, -0.03419074h, 0.1099601h), half4(-0.2261788h, -0.344937h, 0.1192843h, -0.3341991h), half4(0.3163068h, -0.005108079h, 0.2427121h, 0.0291121h)) * a01;
    r0 += half4x4(half4(0.1738463h, -1.170177h, -0.892192h, -0.1937314h), half4(0.01173653h, 0.185187h, 0.01322527h, -0.04549139h), half4(-0.3275328h, -0.629724h, -0.3641571h, -0.1934023h), half4(-0.1714005h, -0.6435565h, -0.4463281h, 0.65509h)) * a11;
    r0 += half4x4(half4(-0.07826752h, 0.07138868h, -0.1679357h, 0.09027107h), half4(-0.06388243h, -0.03798743h, 0.07304513h, 0.1486174h), half4(0.04739867h, -0.03526699h, -0.1708818h, -0.08697201h), half4(0.23037h, -0.3663027h, 0.2248516h, -0.02182668h)) * a21;
    r0 += half4x4(half4(0.07257095h, -0.2522644h, -0.02010408h, 0.1036278h), half4(-0.05941794h, 0.0498614h, -0.05101608h, 0.001174528h), half4(-0.1063653h, -0.2444852h, -0.04013167h, -0.03021687h), half4(-0.3908519h, 0.2991122h, 0.1888229h, -0.2099669h)) * a02;
    r0 += half4x4(half4(-0.3165589h, 0.2752298h, 0.06525534h, 0.03298067h), half4(0.0911017h, -0.1062985h, -0.2155953h, 0.1552582h), half4(-0.2057613h, -0.2001841h, 0.09159254h, -0.11089h), half4(0.3477517h, -0.1221793h, 0.1507759h, -0.01513325h)) * a12;
    r0 += half4x4(half4(-0.02284787h, -0.1834781h, -0.02958672h, 0.169293h), half4(0.00198679h, -0.07739677h, -0.1417797h, 0.02028027h), half4(0.07150687h, 0.1017018h, 0.06683023h, -0.05205586h), half4(0.2472976h, 0.1087388h, 0.03041923h, -0.03158655h)) * a22;
    r0 += half4x4(half4(0.136774h, -0.2784984h, -0.04696h, -0.02825781h), half4(0.2407544h, -0.05368168h, -0.1925922h, 0.02743535h), half4(-0.1150509h, 0.1132924h, 0.0579338h, -0.07048801h), half4(0.07177019h, 0.1201262h, -0.05284692h, -0.001093195h)) * b00;
    r0 += half4x4(half4(0.1419432h, -0.2548478h, -0.2556852h, 0.03557523h), half4(0.1091244h, -0.2535395h, 0.1327983h, 0.01891411h), half4(-0.08947407h, -0.427226h, -0.5883883h, -0.3063986h), half4(0.09499776h, -0.0570269h, 0.01427746h, 0.003898527h)) * b10;
    r0 += half4x4(half4(0.08907513h, -0.07039698h, 0.1109947h, 0.001362092h), half4(0.10648h, -0.1347725h, -0.5303572h, 0.04758508h), half4(0.05951235h, 0.4068136h, 0.7424834h, -0.2188132h), half4(0.06627556h, -0.04356656h, -0.01694263h, 0.005124929h)) * b20;
    r0 += half4x4(half4(-0.1116167h, -0.2671987h, 0.07155731h, 0.01600841h), half4(0.1746166h, 0.2238477h, -0.08853146h, 0.1126234h), half4(0.394217h, -0.362372h, 0.07318553h, 0.06541511h), half4(0.02172365h, 0.2041016h, 0.09190532h, -0.06796339h)) * b01;
    r0 += half4x4(half4(0.3344206h, -0.06501238h, 0.3668225h, -0.202437h), half4(-0.3152411h, -0.4052666h, -0.005069425h, -0.8238564h), half4(0.05255041h, 0.5963359h, -0.03777832h, 0.8540849h), half4(-0.06847762h, 0.3124483h, 0.1195026h, 0.1455727h)) * b11;
    r0 += half4x4(half4(0.03011798h, -0.1705634h, 0.2094822h, 0.04763129h), half4(0.1818173h, 0.3344225h, 0.5052646h, -0.1134709h), half4(-0.1791534h, -0.505685h, -0.7161744h, -0.1581963h), half4(0.1669643h, 0.1310214h, 0.1935187h, 0.01439022h)) * b21;
    r0 += half4x4(half4(0.1728471h, 0.07202141h, 0.03126739h, 0.0226048h), half4(-0.01871872h, 0.01741419h, -0.1285228h, -0.03682809h), half4(-0.4241021h, 0.2770294h, 0.2722316h, -0.2723588h), half4(-0.01297791h, 0.03883363h, 0.04458011h, -0.02426696h)) * b02;
    r0 += half4x4(half4(0.173405h, -0.06553154h, -0.01320055h, -0.03696781h), half4(0.3438401h, -0.0299101h, -0.2656124h, 0.1081137h), half4(0.3552318h, -0.3162175h, 0.01445426h, 0.2492629h), half4(0.06174993h, 0.2085725h, 0.1182698h, -0.08566272h)) * b12;
    r0 += half4x4(half4(0.04351578h, -0.1083482h, -0.04958633h, 0.003871464h), half4(0.1615197h, -0.004730986h, -0.2880923h, 0.07602821h), half4(-0.04741155h, 0.1534432h, 0.240376h, -0.152419h), half4(0.02839244h, 0.1014511h, -0.01120278h, 0.04830363h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.09027992h, 0.1683837h, 0.430618h, 1.36116h) * min(r0, half4(0.0h));
    half4 r1 = half4(-1.686415h, -0.1065247h, -3.879351h, -0.2425905h);
    r1 += half4x4(half4(-0.1237068h, 0.02825718h, -0.04103627h, -0.07183465h), half4(-0.1441157h, 0.07751294h, -0.02937741h, -0.1719821h), half4(-0.02591556h, -0.0990477h, -0.002465552h, 0.07118474h), half4(-0.1596518h, -0.05766901h, 0.03075922h, 0.1009263h)) * a00;
    r1 += half4x4(half4(-0.2520556h, 0.1284201h, -0.0210315h, -0.2139711h), half4(-0.2781837h, 0.1287732h, -0.03286694h, -0.3052075h), half4(0.04000701h, -0.1379036h, -0.07015924h, 0.1656871h), half4(0.2077891h, -0.1805408h, -0.1080536h, 0.2103486h)) * a10;
    r1 += half4x4(half4(-0.3509102h, -0.03839516h, -0.04299551h, -0.1340273h), half4(-0.1312868h, 0.01971224h, -0.003056454h, -0.1021536h), half4(0.06899743h, 0.0214445h, 0.0570582h, 0.1168449h), half4(0.08062393h, -0.06114531h, 0.003773149h, 0.006320871h)) * a20;
    r1 += half4x4(half4(-0.2730202h, -0.1559878h, 0.02684656h, -0.0240503h), half4(-0.0150673h, 0.1305682h, 0.002115021h, -0.1434751h), half4(-0.250975h, -0.3157376h, -0.09500611h, 0.2005752h), half4(-0.3064284h, 0.006638087h, -0.03563436h, 0.01855009h)) * a01;
    r1 += half4x4(half4(-0.6877373h, -0.2087053h, -0.1888272h, 0.03785705h), half4(0.5711976h, 0.1524434h, 0.03639667h, -0.1848836h), half4(-0.864753h, 0.02098851h, -0.1684552h, 0.4345697h), half4(-0.2416456h, 0.01503129h, -0.1280294h, -0.3296554h)) * a11;
    r1 += half4x4(half4(-0.1777408h, 0.01789751h, -0.01327707h, -0.2311751h), half4(-0.2642009h, 0.03791646h, -0.03023865h, -0.2432988h), half4(0.2790076h, 0.01433696h, 0.0184732h, 0.1024904h), half4(0.2847355h, 0.05421154h, 0.04156102h, 0.1497507h)) * a21;
    r1 += half4x4(half4(-0.2632003h, 0.0205923h, -0.08494697h, -0.002278771h), half4(0.06327617h, 0.0566796h, 0.01043155h, -0.006398761h), half4(-0.2179437h, -0.03405669h, -0.05662826h, 0.07711135h), half4(0.06490485h, -0.07603279h, 0.03761599h, 0.2203874h)) * a02;
    r1 += half4x4(half4(-0.1456111h, 0.09001897h, 0.07014681h, 0.05881457h), half4(-0.2422946h, 0.07211195h, -0.01360504h, -0.2447586h), half4(-0.1541309h, 0.002788666h, -0.0918733h, 0.1108781h), half4(-0.346699h, -0.07760982h, -0.07455069h, -0.02485355h)) * a12;
    r1 += half4x4(half4(-0.3685088h, 0.0202055h, -0.08381176h, -0.1595799h), half4(-0.02048837h, -0.01694477h, -0.005402505h, -0.08079143h), half4(-0.1579377h, 0.00907539h, 0.01778631h, -0.02473121h), half4(-0.001146793h, -0.04575046h, 0.02069939h, 0.03020003h)) * a22;
    r1 += half4x4(half4(-0.1481291h, -0.006765804h, -0.05447247h, -0.006533845h), half4(-0.2128955h, 0.1010279h, -0.04275174h, -0.05181546h), half4(0.2008404h, -0.1021955h, 0.1039218h, 0.1007862h), half4(0.01375464h, 0.03003564h, 0.03259295h, 0.0133449h)) * b00;
    r1 += half4x4(half4(-0.1631288h, -0.01217907h, -0.06708632h, -0.1853781h), half4(0.2557714h, -0.1040771h, -0.007521165h, 0.02476576h), half4(-0.1057434h, -0.2635126h, 0.01623806h, 0.4107236h), half4(0.2982609h, -0.0894607h, 0.04586398h, 0.1394218h)) * b10;
    r1 += half4x4(half4(-0.07841301h, -0.01318258h, -0.007665124h, -0.06688729h), half4(0.06868091h, -0.01836021h, -0.004919084h, 0.04288444h), half4(0.3997241h, 0.1419749h, 0.005426552h, 0.1526967h), half4(0.2260464h, 0.01192709h, 0.03380141h, 0.0725816h)) * b20;
    r1 += half4x4(half4(0.1205764h, -0.02034493h, -0.03137951h, 0.0403835h), half4(0.1016261h, 0.1061545h, 0.03528648h, -0.1148875h), half4(-0.4892321h, -0.2289178h, -0.1302072h, 0.02823225h), half4(0.1958116h, -0.01946638h, 0.05434846h, 0.03285203h)) * b01;
    r1 += half4x4(half4(0.3669881h, 0.006744178h, -0.03180793h, 0.1792644h), half4(0.8937528h, -0.3001168h, 0.116542h, 1.468065h), half4(0.02474907h, 1.027556h, 0.9703683h, -1.604839h), half4(0.05245866h, -0.134917h, 0.02454948h, 0.5513688h)) * b11;
    r1 += half4x4(half4(-0.1519507h, -0.05555518h, -0.03768974h, -0.09746166h), half4(0.6487233h, 0.1789085h, 0.102805h, 0.2424992h), half4(-0.4911587h, -0.3174817h, -0.07110418h, 0.2225586h), half4(0.3848159h, 0.04348007h, 0.05643089h, 0.1365325h)) * b21;
    r1 += half4x4(half4(0.04352679h, 0.04086808h, 0.03276993h, -0.03850853h), half4(-0.08871195h, -0.01743268h, -0.03522329h, 0.008923773h), half4(0.1697534h, -0.01982428h, 0.08950894h, 0.3718935h), half4(0.0352494h, -0.0201967h, 0.02195377h, 0.05838522h)) * b02;
    r1 += half4x4(half4(0.04825684h, 0.03670565h, 0.007404016h, 0.009115193h), half4(-0.247366h, 0.107591h, -0.04273301h, -0.1961494h), half4(-0.236153h, -0.2414466h, -0.08530509h, -0.02090603h), half4(0.2696473h, 0.0278927h, 0.08617401h, 0.03059792h)) * b12;
    r1 += half4x4(half4(0.09698457h, -0.02666217h, 0.001145764h, 0.009984702h), half4(-0.284779h, -0.03625463h, -0.05278952h, -0.172089h), half4(0.4776105h, 0.01252891h, 0.04140784h, 0.3376395h), half4(-0.008149337h, 0.008890215h, 0.02123655h, -0.04017618h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(0.1711793h, -0.676638h, 0.4300809h, 0.3282164h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_6(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(-0.2526239h, 0.3700872h, -0.1838483h, -0.311671h);
    r0 += half4x4(half4(0.01768835h, 0.1331473h, 0.1120632h, -0.05114857h), half4(-0.1616852h, -0.1374845h, 0.3346374h, 0.1480754h), half4(0.1671085h, 0.1748958h, -0.2952515h, -0.03231104h), half4(0.01193676h, 0.001241474h, -0.0147327h, 0.02549337h)) * a00;
    r0 += half4x4(half4(-0.1844156h, 0.07131732h, 0.1866079h, -0.1326567h), half4(-0.3734758h, -0.3885724h, -1.086872h, 0.0009400169h), half4(0.1261082h, 0.2065071h, -0.05043413h, 0.03553467h), half4(0.06525996h, -0.0163318h, 0.190595h, 0.02458764h)) * a10;
    r0 += half4x4(half4(-0.007206682h, 0.03566348h, -0.4299005h, -0.1611064h), half4(-0.233267h, -0.2521378h, -0.6165029h, 0.02562895h), half4(0.07662568h, 0.06693789h, 0.1401868h, -0.03274533h), half4(0.08832729h, -0.09668971h, -0.1288705h, 0.06444929h)) * a20;
    r0 += half4x4(half4(-0.04120132h, 0.05430198h, 0.08436687h, -0.04596642h), half4(0.07934239h, 0.637261h, -0.07033439h, -0.3110396h), half4(-0.1132171h, -0.2305456h, -0.04544465h, 0.103793h), half4(-0.02203804h, -0.156549h, 0.00668466h, 0.02244362h)) * a01;
    r0 += half4x4(half4(0.5349197h, 0.2009397h, -0.07979767h, -0.6701531h), half4(0.4937703h, 1.853544h, -0.5435775h, -0.9922867h), half4(0.007313773h, -0.006589667h, 0.5351513h, 0.0153871h), half4(0.1504447h, 0.1501858h, 0.09213439h, 0.2691518h)) * a11;
    r0 += half4x4(half4(-0.1840338h, 0.0696009h, 0.1895477h, -0.1388948h), half4(-0.23527h, -0.2217859h, -0.6377094h, -0.1481826h), half4(0.1044866h, 0.04717377h, -0.1213252h, 0.05809123h), half4(0.03492015h, -0.02066243h, 0.04525302h, 0.08203571h)) * a21;
    r0 += half4x4(half4(0.0133156h, 0.08560462h, -0.03467451h, -0.1418976h), half4(-0.6964995h, 0.06095333h, 0.09143366h, -0.4166199h), half4(0.09686767h, -0.152255h, -0.0706275h, -0.03851035h), half4(0.02771791h, -0.06981575h, 0.04162329h, 0.03745134h)) * a02;
    r0 += half4x4(half4(-0.02166103h, 0.03295866h, 0.08592799h, -0.1296023h), half4(0.05567751h, -0.4735411h, -0.09851337h, -0.268297h), half4(-0.02227773h, 0.1724222h, 0.004264969h, 0.01963103h), half4(-0.07720137h, -0.07524512h, 0.02406078h, 0.02325818h)) * a12;
    r0 += half4x4(half4(-0.01188334h, 0.05855527h, 0.1179645h, -0.07690171h), half4(-0.1977691h, 0.1139557h, 0.3818979h, 0.02850453h), half4(0.1358946h, -0.01845417h, -0.2943115h, 0.009913014h), half4(0.01531516h, -0.1708844h, -0.1167373h, 0.05281624h)) * a22;
    r0 += half4x4(half4(0.02441107h, 0.01207735h, 0.09993841h, -0.07481866h), half4(-0.01197119h, 0.008686804h, 0.0h, -0.003363816h), half4(-0.003965824h, 0.149433h, -0.1513095h, 0.01485614h), half4(0.03052308h, 0.0830724h, 0.11436h, 0.01268485h)) * b00;
    r0 += half4x4(half4(-0.03367341h, -0.3005472h, 0.9932298h, -0.07367687h), half4(0.03371499h, 0.0682347h, -0.1231642h, -0.03201627h), half4(-0.06022043h, 0.04385397h, 0.6143362h, -0.3069777h), half4(0.03978678h, 0.03102798h, -0.2164838h, -0.01798733h)) * b10;
    r0 += half4x4(half4(-0.04411124h, -0.2173284h, 0.544391h, 0.06993574h), half4(0.005693712h, 0.1031668h, -0.02992351h, -0.02273807h), half4(-0.1798548h, 0.1159084h, -0.6923214h, -0.06060309h), half4(0.07852703h, 0.05054349h, -0.2569985h, 0.06035861h)) * b20;
    r0 += half4x4(half4(0.1473484h, -0.2845114h, -0.05185923h, 0.3300078h), half4(-0.05395187h, 0.1280201h, 0.05056208h, -0.04288923h), half4(0.001462134h, -0.2934158h, -0.1579212h, -0.08911513h), half4(-0.1696298h, -0.03443891h, 0.1028498h, -0.06301618h)) * b01;
    r0 += half4x4(half4(0.4653996h, 1.107533h, 0.1942751h, 0.5903829h), half4(-0.1545641h, -0.3971965h, -0.1808468h, -0.147436h), half4(-0.2252383h, -0.6017575h, -0.02952844h, 0.2314092h), half4(-0.3123209h, -1.216947h, -0.1308742h, -0.1219916h)) * b11;
    r0 += half4x4(half4(-0.111728h, -0.02218631h, 0.6880951h, 0.0184003h), half4(-0.004008752h, 0.03067816h, -0.05276446h, -0.06401946h), half4(-0.04419831h, 0.4662875h, 0.7868998h, -0.2773989h), half4(0.05241127h, -0.07395891h, -0.2600028h, 0.0526128h)) * b21;
    r0 += half4x4(half4(0.08919473h, -0.1664169h, 0.0364299h, 0.1322691h), half4(0.02415898h, 0.06472799h, -0.01551593h, -0.01968745h), half4(0.4072507h, 0.07817018h, 0.04598111h, 0.4406076h), half4(0.03848471h, 0.07313729h, 0.04927137h, -0.03411981h)) * b02;
    r0 += half4x4(half4(0.002679858h, 0.09568213h, 0.05577332h, 0.2203344h), half4(-0.1257625h, -0.005054471h, -0.01077437h, -0.04811696h), half4(0.0006407179h, 0.06920806h, -0.2042026h, -0.04926099h), half4(-0.2206491h, -0.1181485h, 0.1284696h, -0.06003929h)) * b12;
    r0 += half4x4(half4(-0.02083h, -0.331335h, -0.09409714h, 0.01253276h), half4(0.01504398h, 0.03629997h, -0.02438258h, 0.0244915h), half4(0.04695063h, 0.03302465h, -0.1940945h, 0.04163942h), half4(0.04466273h, -0.01620636h, 0.0201733h, 0.03126415h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.1189385h, 0.1324936h, -0.01272062h, 1.67953h) * min(r0, half4(0.0h));
    half4 r1 = half4(0.4522848h, 0.4846391h, -0.7442549h, -0.5385077h);
    r1 += half4x4(half4(-0.01606441h, 0.006200799h, -0.01851718h, -0.07519361h), half4(0.3328673h, -0.1393778h, -0.03067745h, 0.09591651h), half4(0.03728621h, 0.1388634h, 0.002074707h, -0.02541585h), half4(-0.1455732h, 0.05992774h, 0.00751953h, 0.002234294h)) * a00;
    r1 += half4x4(half4(0.01900422h, -0.162102h, -0.04381121h, 0.01584126h), half4(-0.2424695h, 0.1134696h, -0.05107641h, -0.2095564h), half4(-0.06867628h, -0.0401943h, 0.01338339h, -0.02536063h), half4(-0.05095456h, -0.129249h, -0.01156546h, -0.05422606h)) * a10;
    r1 += half4x4(half4(-0.01715475h, -0.04403531h, -0.09315039h, -0.04639448h), half4(-0.1033445h, 0.2623856h, 0.00949077h, 0.142081h), half4(-0.05226377h, -0.1077128h, -0.01027268h, 0.0009954419h), half4(-0.09487816h, -0.091166h, 0.05944354h, 0.04824388h)) * a20;
    r1 += half4x4(half4(-0.1776102h, 0.09695246h, 0.0218919h, -0.04465271h), half4(-0.7260046h, 0.6911565h, 0.1181097h, -0.1511746h), half4(-0.01344697h, -0.4041168h, 0.036844h, 0.02352347h), half4(-0.04195874h, -0.1784782h, 0.03781002h, 0.1581443h)) * a01;
    r1 += half4x4(half4(-0.09654088h, -0.1465831h, -0.0754895h, -0.03315995h), half4(1.135663h, -0.2384089h, -0.510052h, 0.5092037h), half4(0.1136355h, -0.1182824h, 0.02020722h, 0.07545889h), half4(0.0912604h, 0.2193059h, 0.2221562h, 0.5583967h)) * a11;
    r1 += half4x4(half4(-0.2311237h, -0.1735206h, -0.02210386h, 0.02726341h), half4(-0.01417112h, 0.01417114h, -0.1278437h, -0.3914915h), half4(0.2344969h, 0.05274485h, 0.009985604h, -0.01900292h), half4(-0.07133569h, -0.1171229h, 0.01998264h, 0.008044332h)) * a21;
    r1 += half4x4(half4(-0.006881154h, -0.03517995h, 0.03931713h, -0.03404529h), half4(-0.1151786h, -0.1820818h, 0.09244832h, -0.08295541h), half4(-0.05562775h, 0.03291405h, 0.007760216h, 0.1187853h), half4(-0.0686733h, -0.04833403h, 0.0002669502h, 0.08027566h)) * a02;
    r1 += half4x4(half4(0.1782335h, 0.1220981h, 0.01417862h, -0.07540716h), half4(1.229459h, 0.7559415h, 0.1498484h, 0.02329231h), half4(-0.2579682h, -0.2055137h, -0.009663565h, -0.01218485h), half4(-0.2507691h, -0.1840486h, 0.02513402h, 0.1636268h)) * a12;
    r1 += half4x4(half4(0.01779724h, 0.01588873h, -0.0060891h, -0.06339793h), half4(-0.2916469h, -0.03935286h, -0.02419899h, 0.004022859h), half4(0.06028606h, 0.02797533h, 0.002997509h, -0.01476223h), half4(0.1275845h, 0.03903568h, 0.01784657h, 0.03070101h)) * a22;
    r1 += half4x4(half4(-0.2502624h, 0.008247796h, 0.02020026h, 0.06437251h), half4(0.1051564h, 0.04147929h, -0.00788508h, 0.0007513073h), half4(-0.2290518h, 0.2889183h, 0.1300139h, -0.04862505h), half4(-0.01237642h, 0.1115745h, 0.003515776h, -0.03195496h)) * b00;
    r1 += half4x4(half4(0.4398988h, 0.06103063h, -0.05795417h, -0.03685011h), half4(-0.1097234h, 0.0422308h, -0.007103107h, -0.03143049h), half4(0.4189828h, -0.4675395h, -0.09519319h, 0.3450555h), half4(-0.2626156h, -0.1389379h, 0.005768183h, -0.02205293h)) * b10;
    r1 += half4x4(half4(-0.1203103h, 0.06836189h, 0.08624808h, 0.1062301h), half4(0.07691307h, 0.02508562h, -0.01226591h, -0.001692397h), half4(0.00449232h, 0.1936941h, -0.01784609h, -0.2192824h), half4(-0.01603603h, -0.09708195h, 0.03965776h, 0.03409344h)) * b20;
    r1 += half4x4(half4(0.3983381h, -0.2095477h, -0.09434506h, 0.02774199h), half4(-0.07524776h, 0.06190442h, -0.009942005h, -0.03659242h), half4(0.2650389h, -0.5214871h, -0.07252014h, 0.1209637h), half4(-0.3545322h, -0.1266537h, 0.07077282h, 0.1541215h)) * b01;
    r1 += half4x4(half4(1.112724h, 1.025673h, -0.441329h, -0.888654h), half4(0.06077125h, -0.1313585h, 0.03879282h, 0.2229851h), half4(-0.02191378h, 1.260758h, 1.307557h, -0.4007568h), half4(-0.6050716h, -0.1556891h, 0.1825052h, 0.8361096h)) * b11;
    r1 += half4x4(half4(-0.7263545h, 0.06277601h, 0.06352977h, 0.09728768h), half4(0.1122594h, 0.09213353h, -0.07867761h, -0.1482635h), half4(-0.05641213h, -0.5269744h, -0.1413907h, 0.1054873h), half4(-0.006454808h, -0.2282114h, 0.01630273h, 0.01238587h)) * b21;
    r1 += half4x4(half4(-0.06014932h, -0.01401899h, 0.02779436h, 0.1093547h), half4(0.02965604h, 0.02617358h, 0.01230784h, -0.03343386h), half4(0.06406386h, 0.1759719h, -0.06138882h, -0.1010527h), half4(-0.01004499h, -0.1034606h, 0.038918h, 0.04278189h)) * b02;
    r1 += half4x4(half4(-0.7916522h, -0.1628886h, -0.04215318h, 0.1175505h), half4(0.09594765h, 0.148537h, -0.03933751h, -0.156239h), half4(-0.4609798h, -0.4806235h, -0.1045879h, -0.07145144h), half4(-0.01101834h, -0.1702428h, 0.04684978h, 0.09155421h)) * b12;
    r1 += half4x4(half4(0.3669701h, -0.2196484h, -0.01417053h, 0.05718383h), half4(0.1827836h, 0.1329059h, -0.02087787h, -0.1203667h), half4(0.09944615h, 0.1676552h, 0.09506904h, -0.04813339h), half4(0.06241814h, 0.08338036h, 0.006185831h, 0.007033627h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(0.08657693h, -0.06902099h, 0.4910942h, 0.9752775h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_body_7(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::write> dst0 [[texture(2)]],
    texture2d<half, access::write> dst1 [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst0.get_width() || gid.y >= dst0.get_height()) { return; }
    int2 pos = int2(gid);
    half4 a00 = sample_clamped(src0, pos, int2(-1, -1));
    half4 a10 = sample_clamped(src0, pos, int2(0, -1));
    half4 a20 = sample_clamped(src0, pos, int2(1, -1));
    half4 a01 = sample_clamped(src0, pos, int2(-1, 0));
    half4 a11 = sample_clamped(src0, pos, int2(0, 0));
    half4 a21 = sample_clamped(src0, pos, int2(1, 0));
    half4 a02 = sample_clamped(src0, pos, int2(-1, 1));
    half4 a12 = sample_clamped(src0, pos, int2(0, 1));
    half4 a22 = sample_clamped(src0, pos, int2(1, 1));
    half4 b00 = sample_clamped(src1, pos, int2(-1, -1));
    half4 b10 = sample_clamped(src1, pos, int2(0, -1));
    half4 b20 = sample_clamped(src1, pos, int2(1, -1));
    half4 b01 = sample_clamped(src1, pos, int2(-1, 0));
    half4 b11 = sample_clamped(src1, pos, int2(0, 0));
    half4 b21 = sample_clamped(src1, pos, int2(1, 0));
    half4 b02 = sample_clamped(src1, pos, int2(-1, 1));
    half4 b12 = sample_clamped(src1, pos, int2(0, 1));
    half4 b22 = sample_clamped(src1, pos, int2(1, 1));
    half4 r0 = half4(-0.003085628h, -0.007423088h, 0.0122525h, 0.04544604h);
    r0 += half4x4(half4(-0.04322815h, -0.005647101h, 0.02610373h, 0.02638969h), half4(-0.02059987h, -0.05307481h, -0.03991276h, -0.04653848h), half4(0.1273741h, 0.06508761h, -0.01422291h, -0.01460926h), half4(0.001532223h, -0.03729055h, 0.002041597h, 0.01038733h)) * a00;
    r0 += half4x4(half4(0.05380335h, -0.1241147h, -0.01518389h, 0.04910699h), half4(-0.1166297h, -0.01390015h, 0.06507239h, -0.0182431h), half4(0.08638552h, 0.1230138h, -0.06846759h, 0.07205015h), half4(-0.02844631h, 0.1978311h, -0.06242607h, -0.04350711h)) * a10;
    r0 += half4x4(half4(-0.08350614h, -0.03172411h, 0.131958h, -0.1094898h), half4(0.01710169h, -0.03612575h, -0.06812522h, 0.06272828h), half4(-0.09420547h, 0.02423934h, -0.02773912h, 0.04897989h), half4(0.0909589h, 0.01724638h, -0.05761281h, 0.06003064h)) * a20;
    r0 += half4x4(half4(-0.01192052h, 0.05180241h, 0.001896991h, 0.007820453h), half4(0.08770429h, -0.0119697h, -0.1010309h, -0.01729032h), half4(-0.007352281h, -0.1753261h, 0.1093454h, 0.02373138h), half4(0.02707807h, -0.06088516h, -0.05833723h, -0.01285734h)) * a01;
    r0 += half4x4(half4(0.2355029h, 0.04923602h, -0.003397992h, -0.2736741h), half4(0.6587068h, 0.6554199h, 0.5871679h, -0.3303102h), half4(-0.2270845h, 0.04224007h, 0.2735549h, -0.2528704h), half4(-0.01553821h, 0.1049859h, 0.5305852h, 0.01949632h)) * a11;
    r0 += half4x4(half4(0.04863605h, 0.04708573h, -0.05734591h, 0.02532244h), half4(0.08030083h, -0.01751387h, -0.04000462h, 0.008275697h), half4(0.09934232h, -0.03953151h, -0.07072958h, 0.06409909h), half4(-0.002265308h, -0.1201678h, -0.07342295h, -0.06203747h)) * a21;
    r0 += half4x4(half4(-0.0406133h, 0.005138765h, 0.03967021h, 0.04598598h), half4(-0.02053584h, -0.02316348h, -0.04887979h, -0.0025761h), half4(-0.02667814h, -0.01325267h, -0.09428309h, -0.03171931h), half4(0.03930407h, 0.01038367h, -0.03315395h, -0.002536489h)) * a02;
    r0 += half4x4(half4(-0.01431964h, -0.06066797h, -0.01720115h, 0.03870139h), half4(-0.06118996h, -0.02099336h, 0.06643263h, 0.02113382h), half4(-0.02007727h, 0.05210834h, 0.0292755h, 0.04318196h), half4(0.001778122h, 0.05866998h, -0.0691384h, -0.007626889h)) * a12;
    r0 += half4x4(half4(-0.02239179h, -0.01729403h, 0.03441011h, 0.01941852h), half4(0.01286728h, 0.01408046h, -0.03754325h, -0.02694266h), half4(0.02545768h, -0.04690037h, -0.01150572h, -0.01411452h), half4(-0.0267786h, 0.05286351h, 0.005406743h, 0.0199827h)) * a22;
    r0 += half4x4(half4(-0.02467647h, -0.06079484h, -0.03382889h, 0.02800714h), half4(-0.02917782h, 0.1076914h, -0.07649932h, -0.04287694h), half4(-0.03368765h, 0.05165021h, 0.005075227h, -0.08480866h), half4(-0.01888962h, 0.06055915h, -0.0348413h, 0.01087619h)) * b00;
    r0 += half4x4(half4(0.2283364h, 0.1277557h, -0.03100962h, -0.005488709h), half4(0.02324692h, -0.1768643h, -0.1800158h, 0.1030534h), half4(-0.2316317h, -0.5351842h, 0.3003349h, 0.117417h), half4(0.04662951h, 0.09921901h, -0.07576848h, 0.01330486h)) * b10;
    r0 += half4x4(half4(-0.05140744h, 0.1379473h, 0.04650994h, 0.0006737396h), half4(-0.399098h, -0.008209822h, -0.02333709h, 0.06746581h), half4(-0.01967792h, -0.02723347h, 0.3532366h, -0.3433217h), half4(0.03719325h, -0.02127094h, -0.08878908h, 0.06754003h)) * b20;
    r0 += half4x4(half4(-0.1208599h, 0.08696064h, 0.1595316h, 0.0348761h), half4(-0.2510207h, -0.1523982h, 0.02785874h, 0.123128h), half4(0.4004736h, -0.40225h, -0.131727h, 0.03645176h), half4(-0.03353165h, 0.08029971h, 0.0879267h, -0.03783065h)) * b01;
    r0 += half4x4(half4(0.3969753h, -0.1793772h, 0.3773443h, -0.2750243h), half4(-0.3643388h, -0.03518852h, -0.2843402h, -0.3596005h), half4(0.1116678h, 0.02912549h, -0.1720792h, 0.2813109h), half4(0.0187973h, 0.03349821h, 0.1077499h, -0.05764993h)) * b11;
    r0 += half4x4(half4(-0.157633h, 0.1621439h, 0.1586373h, -0.01327725h), half4(0.1249519h, -0.03041563h, -0.1524385h, 0.09862643h), half4(-0.4699523h, 0.5946889h, 0.2966296h, 0.06133427h), half4(0.08208724h, -0.1276891h, -0.08246345h, 0.01089211h)) * b21;
    r0 += half4x4(half4(0.04947286h, 0.08907261h, -0.06068981h, -0.01833035h), half4(-0.0272069h, 0.03854371h, -0.2302617h, 0.0995867h), half4(0.02224272h, -0.06229508h, -0.3299522h, -0.07930169h), half4(-0.003991118h, -0.000474657h, 0.07648007h, 0.02569748h)) * b02;
    r0 += half4x4(half4(0.1775952h, 0.1698947h, -0.0914713h, 0.0009101918h), half4(-0.1833944h, -0.05407025h, 0.1318699h, 0.09460439h), half4(0.2581258h, 0.4129293h, -0.3106054h, 0.05908285h), half4(-0.001750729h, -0.04850528h, 0.1077564h, -0.04071757h)) * b12;
    r0 += half4x4(half4(-0.04110243h, -0.06015268h, -0.06319614h, -0.06858855h), half4(-0.01304503h, 0.007244114h, -0.03583344h, 0.007488823h), half4(0.05761066h, -0.04046054h, 0.02349508h, -0.07705937h), half4(0.005821451h, -0.04518821h, -0.03993709h, 0.001595218h)) * b22;
    r0 = max(r0, half4(0.0h)) + half4(0.3649489h, 0.1335024h, 0.3824012h, 2.898616h) * min(r0, half4(0.0h));
    half4 r1 = half4(-0.006020039h, 0.03399533h, -0.6372064h, 0.05624122h);
    r1 += half4x4(half4(0.01756856h, -0.1108514h, 0.02429495h, -0.01753902h), half4(-0.008517418h, -0.000130173h, 0.004710595h, 0.05044557h), half4(-0.01056064h, 0.1092286h, 0.02889966h, 0.09306852h), half4(0.07121982h, -0.007425346h, -0.005643474h, -0.02825277h)) * a00;
    r1 += half4x4(half4(0.04322152h, -0.331591h, -0.06770114h, -0.1247074h), half4(-0.006760259h, -0.09899567h, -0.01364036h, -0.05552836h), half4(-0.03818771h, 0.05025946h, 0.0435606h, 0.02021324h), half4(-0.1600785h, -0.05729381h, -0.000664735h, 0.08234279h)) * a10;
    r1 += half4x4(half4(-0.04746045h, -0.3472538h, -0.1155015h, 0.008870011h), half4(0.05361646h, 0.09100135h, 0.02814468h, -0.005698419h), half4(0.007468359h, 0.007560654h, -0.00352396h, -0.03617533h), half4(0.0248151h, 0.1071487h, -0.004280895h, -0.02415419h)) * a20;
    r1 += half4x4(half4(-0.07833019h, -0.04603277h, 0.04437359h, 0.0008884125h), half4(0.0268968h, 0.04722062h, 0.006427158h, 0.04599924h), half4(0.08782183h, 0.113189h, -0.05009569h, -0.05894844h), half4(0.0606553h, 0.02610563h, 0.01198508h, 0.02551768h)) * a01;
    r1 += half4x4(half4(0.1323325h, -0.4103556h, 0.06605767h, -0.4339267h), half4(0.3460871h, 0.04131379h, -0.2043701h, -0.1560303h), half4(0.1066133h, 0.4440586h, 0.0363851h, -0.05395488h), half4(0.1052077h, -0.1892278h, 0.03263017h, -0.06389606h)) * a11;
    r1 += half4x4(half4(-0.1063727h, -0.3510193h, -0.04498419h, -0.01494627h), half4(-0.00755929h, 0.157418h, -0.001005489h, -0.04880108h), half4(0.06878297h, 0.08106183h, 0.04397138h, 0.03048327h), half4(0.1859554h, -0.04410535h, 0.01184182h, 0.1118532h)) * a21;
    r1 += half4x4(half4(-0.008380448h, 0.005649427h, 0.005950612h, 0.009038819h), half4(0.02524991h, -0.04207582h, 0.02020678h, -0.01023137h), half4(-0.04896549h, 0.207112h, -0.06746078h, 0.261282h), half4(0.004520792h, 0.04618192h, 0.01225379h, 0.02734078h)) * a02;
    r1 += half4x4(half4(0.0488538h, -0.03850787h, 0.04498309h, 0.001255015h), half4(0.01865638h, -0.09572747h, 0.04822205h, -0.008424293h), half4(-0.1939788h, 0.2214137h, -0.06056461h, 0.006820053h), half4(-0.05614186h, 0.02740393h, 0.01573408h, 0.04805711h)) * a12;
    r1 += half4x4(half4(0.01092945h, -0.09596216h, 0.01025236h, 0.008431003h), half4(0.008441257h, -0.004652281h, 0.01111381h, 0.0644919h), half4(0.04528357h, 0.06583697h, 0.01128807h, 0.07373899h), half4(-0.06778644h, -0.009072346h, -0.0015138h, -0.03183536h)) * a22;
    r1 += half4x4(half4(0.005387104h, -0.004280971h, 0.006523129h, 0.0379912h), half4(-0.09781306h, 0.01756856h, -0.00568263h, 0.0551577h), half4(0.0263835h, 0.02738794h, 0.1068327h, 0.4068462h), half4(-0.08516328h, -0.004458608h, -0.001207474h, 0.01177943h)) * b00;
    r1 += half4x4(half4(0.007571211h, 0.2691343h, 0.01698843h, -0.06401347h), half4(-0.02762758h, -0.06524751h, 0.03847105h, 0.1334458h), half4(0.6693604h, -0.3128059h, 0.1069932h, -0.137472h), half4(-0.1186726h, 0.1425319h, 0.0h, 0.0086545h)) * b10;
    r1 += half4x4(half4(-0.01018059h, -0.06313134h, 0.003208928h, -0.03955787h), half4(0.01225956h, -0.3361015h, -0.03637337h, 0.0118351h), half4(-0.04928508h, -0.5985693h, -0.1517474h, -0.05413633h), half4(-0.01049155h, 0.1207446h, 0.01886319h, 0.02276694h)) * b20;
    r1 += half4x4(half4(-0.02495593h, -0.151699h, 0.02615162h, -0.1304917h), half4(-0.0315355h, -0.0308187h, 0.01757329h, 0.01625801h), half4(0.426191h, 0.50435h, 0.03429549h, 0.2535258h), half4(-0.05554202h, -0.137039h, 0.02349196h, 0.01373085h)) * b01;
    r1 += half4x4(half4(0.7668918h, -0.09368641h, -0.1586295h, -0.1841125h), half4(-0.3901813h, 0.003260493h, -0.2032313h, -0.3351133h), half4(0.1439212h, 0.1291548h, 0.6465779h, -1.434572h), half4(0.0484171h, 0.0194182h, -0.3469657h, -0.3446537h)) * b11;
    r1 += half4x4(half4(0.01315862h, -0.3747017h, -0.04674189h, -0.03914462h), half4(-0.1121601h, 0.1245162h, 0.01225452h, -0.04727361h), half4(-0.5555142h, -0.6283715h, -0.00582652h, -0.1066092h), half4(0.08256971h, 0.1456893h, -0.02063037h, -0.04323642h)) * b21;
    r1 += half4x4(half4(-0.01673828h, 0.0300199h, 0.005507445h, 0.05395634h), half4(-0.006695034h, 0.1292449h, -0.047482h, 0.02210267h), half4(-0.1203233h, 0.4507639h, -0.1239928h, 0.140133h), half4(0.0116256h, -0.06871588h, 0.02439717h, 0.01419339h)) * b02;
    r1 += half4x4(half4(-0.04787801h, 0.1179898h, -0.0163211h, 0.03229142h), half4(-0.1124614h, -0.07568766h, 0.02534124h, -0.04126658h), half4(-0.5384698h, 0.4918485h, 0.02883332h, 0.1965897h), half4(0.0902227h, -0.1227677h, -0.005852554h, -0.0714698h)) * b12;
    r1 += half4x4(half4(-0.04218129h, 0.008976608h, -0.01216075h, -0.0434002h), half4(0.09660751h, 0.009429173h, -0.02012283h, 0.002527035h), half4(-0.001615813h, -0.04034905h, 0.1277486h, 0.2936725h), half4(0.04233087h, 0.002987473h, -0.003389367h, 0.006940984h)) * b22;
    r1 = max(r1, half4(0.0h)) + half4(0.1945477h, 0.6353785h, 0.2848428h, 0.5071605h) * min(r1, half4(0.0h));
    dst0.write(r0, gid);
    dst1.write(r1, gid);
}

kernel void acnet_upscale(
    texture2d<half, access::read> src0 [[texture(0)]],
    texture2d<half, access::read> src1 [[texture(1)]],
    texture2d<half, access::read> srcLuma [[texture(2)]],
    texture2d<half, access::write> dst [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 result = half4(-0.0008337125h, -0.0002651244h, -0.001416339h, -0.0008032087h);
    result += half4x4(half4(-0.00217591h, 0.0002836399h, -0.0008109479h, -0.001592941h), half4(0.0h, 0.00159647h, 0.0002245756h, 0.001118457h), half4(-0.0006601794h, 0.0002249926h, 0.0005824664h, -0.0002107048h), half4(0.004469712h, 0.001088144h, 0.0008040818h, 7.545662e-05h)) * sample_clamped(src0, pos, int2(-1, -1));
    result += half4x4(half4(-0.001165102h, -0.001401805h, 0.002537674h, 0.00336621h), half4(-0.002292842h, -0.01068477h, 0.001190184h, 0.002234764h), half4(0.01221692h, -0.004238044h, -0.004711601h, -0.002092797h), half4(0.004795077h, 0.0003883169h, -0.003368474h, -0.0001383012h)) * sample_clamped(src0, pos, int2(0, -1));
    result += half4x4(half4(0.002266579h, -0.004511021h, 0.002333025h, 0.001153865h), half4(-0.0003871825h, -0.0005095005h, 0.0003701499h, 0.0h), half4(-0.001390254h, 0.00390616h, -0.003619702h, -0.002371057h), half4(-0.0002911254h, 0.0008493576h, -0.0007609918h, -0.0008461147h)) * sample_clamped(src0, pos, int2(1, -1));
    result += half4x4(half4(0.01336134h, -0.00930839h, -0.002876307h, -0.003775112h), half4(-0.003748279h, -0.0004156715h, -0.00914551h, 0.001753017h), half4(-0.002379628h, -0.0003491786h, 0.0h, -0.0007036164h), half4(0.006004012h, -0.004133084h, -6.467546e-05h, -0.0002822052h)) * sample_clamped(src0, pos, int2(-1, 0));
    result += half4x4(half4(-0.009528317h, 0.05786371h, -0.03934363h, -0.008895788h), half4(0.04887811h, 0.004342169h, 0.00716852h, -0.04928272h), half4(-0.003134849h, -0.03871438h, 0.05456221h, -0.008743082h), half4(-0.0165336h, 0.004282013h, 0.002628828h, -0.01413222h)) * sample_clamped(src0, pos, int2(0, 0));
    result += half4x4(half4(0.003138893h, -0.002196898h, 0.003789153h, -0.002329747h), half4(-0.002400562h, 0.006619756h, -0.003245943h, 0.001341564h), half4(-0.002548641h, -0.001589119h, -0.003315319h, 0.0121261h), half4(0.00010966h, 0.0003142653h, -0.002210667h, 0.005572298h)) * sample_clamped(src0, pos, int2(1, 0));
    result += half4x4(half4(-0.003696898h, -0.00554836h, 0.001404369h, -0.004504857h), half4(-0.0008575143h, 0.0005018501h, 0.001325939h, 0.0009309032h), half4(-0.0002658218h, 0.0008962716h, -0.005654502h, -0.0006498966h), half4(-0.0008641586h, -0.001465088h, 0.00147445h, -0.001341817h)) * sample_clamped(src0, pos, int2(-1, 1));
    result += half4x4(half4(-0.002902074h, -0.008784544h, -0.004111784h, 0.009637263h), half4(-0.00262053h, -0.001998134h, 0.0006006438h, 0.0004373259h), half4(0.001127855h, 0.001045981h, 0.001278922h, -0.003861036h), half4(0.0004796577h, -0.003507146h, -0.001221823h, 0.005204598h)) * sample_clamped(src0, pos, int2(0, 1));
    result += half4x4(half4(-0.00123388h, 0.0002149761h, 0.0h, -0.0002317379h), half4(-0.001462488h, -0.002139364h, -0.001376283h, 0.0002254753h), half4(-0.001071588h, -8.673546e-05h, 0.0001458961h, 0.0007255912h), half4(0.0002190463h, 0.0007327042h, 0.0008162868h, 0.002971893h)) * sample_clamped(src0, pos, int2(1, 1));
    result += half4x4(half4(0.004058047h, -0.00276524h, -0.001997731h, -0.003820209h), half4(9.90407e-05h, 0.0001860387h, 0.0h, 0.0003284719h), half4(-0.06382237h, -0.001676835h, 0.001308517h, 0.01613342h), half4(0.001312315h, -0.001685276h, -0.0005269763h, -0.002169729h)) * sample_clamped(src1, pos, int2(-1, -1));
    result += half4x4(half4(0.0h, 0.009987072h, -0.003450987h, -0.00120221h), half4(0.009205374h, 0.00373001h, -0.002036935h, -0.002846993h), half4(-0.07130629h, -0.07399125h, 0.04194184h, 0.02335826h), half4(0.01191188h, 0.00345798h, -0.006021061h, -0.004124099h)) * sample_clamped(src1, pos, int2(0, -1));
    result += half4x4(half4(-0.001429696h, -0.0007948527h, -0.0001613278h, -0.001045536h), half4(-0.001515364h, 0.005224342h, -0.002700392h, -0.001475911h), half4(0.01873245h, -0.04093817h, 0.03369371h, 0.01936012h), half4(-0.006055655h, 0.00331197h, -0.007809063h, -0.006247856h)) * sample_clamped(src1, pos, int2(1, -1));
    result += half4x4(half4(-0.001820757h, -0.001090162h, 0.004443146h, 0.0002170051h), half4(-0.02115405h, 0.005508774h, -0.004418026h, 0.004434831h), half4(-0.08527801h, 0.03956344h, -0.07931593h, 0.02070381h), half4(0.009258977h, -0.006271196h, 0.00179621h, -0.005564553h)) * sample_clamped(src1, pos, int2(-1, 0));
    result += half4x4(half4(-0.04803583h, 0.002229704h, 0.007110361h, 0.05050123h), half4(-0.001001547h, -0.04497739h, 0.02476165h, -0.0007493499h), half4(0.1473768h, 0.08568364h, 0.1064544h, 0.1402319h), half4(0.01150608h, 0.01909353h, 0.02875775h, 0.01140948h)) * sample_clamped(src1, pos, int2(0, 0));
    result += half4x4(half4(0.0002586357h, -0.0118353h, 0.0006581884h, 0.0006557307h), half4(-0.002376964h, 0.004556425h, -0.001426739h, 0.009840415h), half4(0.003779314h, -0.09158131h, 0.02281409h, -0.08916291h), half4(-0.005276494h, 0.004374842h, -0.007142099h, 0.0112823h)) * sample_clamped(src1, pos, int2(1, 0));
    result += half4x4(half4(0.0h, 0.0006959251h, 0.0007916935h, -0.0002069221h), half4(0.004838114h, 0.007452893h, -0.01132861h, 0.004573067h), half4(0.01888014h, 0.04581748h, -0.04562607h, 0.01975372h), half4(-0.004566597h, -0.006872329h, 0.003428278h, -0.0049463h)) * sample_clamped(src1, pos, int2(-1, 1));
    result += half4x4(half4(0.0006952858h, 0.0008383836h, -0.01005468h, 0.0004882321h), half4(0.00444892h, 0.005883557h, -0.003313735h, -0.02032539h), half4(0.01546478h, 0.03804236h, -0.07847696h, -0.08398759h), half4(-0.005371378h, -0.006403648h, 0.0009920942h, 0.008144788h)) * sample_clamped(src1, pos, int2(0, 1));
    result += half4x4(half4(0.003318375h, 0.002007516h, 0.001503304h, -0.004794761h), half4(0.0004719205h, -0.0003580305h, 0.0004100927h, -0.0005565799h), half4(0.02368689h, 0.003270839h, 0.008446718h, -0.05879797h), half4(-0.002460484h, -0.0007179456h, -0.001164003h, 0.002546068h)) * sample_clamped(src1, pos, int2(1, 1));
    result += half4(srcLuma.read(gid).x);
    dst.write(result, gid);
}

kernel void acnet_pixel_shuffle(
    texture2d<half, access::read> srcMain [[texture(0)]],
    texture2d<half, access::read> upTex [[texture(1)]],
    texture2d<half, access::write> dst [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    uint2 srcPos = uint2(gid.x >> 1, gid.y >> 1);
    uint subIdx = ((gid.y & 1u) << 1) | (gid.x & 1u);
    half y = clamp(upTex.read(srcPos)[subIdx], 0.0h, 1.0h);
    float2 srcSize = float2(srcMain.get_width(), srcMain.get_height());
    float2 dstSize = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5f) / dstSize;
    half4 chromaRGB = sample_catmull_rom(srcMain, uv, srcSize);
    half baseY = dot(chromaRGB.rgb, half3(0.2126h, 0.7152h, 0.0722h));
    half cb = (chromaRGB.b - baseY) * 0.5389092h;
    half cr = (chromaRGB.r - baseY) * 0.6350013h;
    half r = y + 1.5748h * cr;
    half g = y - 0.1873243h * cb - 0.4681243h * cr;
    half b = y + 1.8556h * cb;
    dst.write(half4(clamp(half3(r, g, b), half3(0.0h), half3(1.0h)), chromaRGB.a), gid);
}

"""#
}
