//
//  Anime4KUpscaler.swift
//  GalvadosKit
//
//  本文件内置的 Anime4K-v3.2-Upscale-CNN-x2-(M) 权重转换自官方开源项目：
//  https://github.com/bloc97/Anime4K (glsl/Upscale/Anime4K_Upscale_CNN_x2_M.glsl)
//
//  MIT License
//  Copyright (c) 2019-2021 bloc97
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

/// 基于官方 Anime4K CNN x2 (M) 的 Metal FP16 实时超分辨率管线
final class Anime4KUpscaler: MetalUpscaler {
    private let device: MTLDevice
    private let common: UpscaleCommonPipelines
    private let pool = UpscaleTexturePool()
    private let convPipelines: [MTLComputePipelineState]
    private let convLastPipeline: MTLComputePipelineState
    private let depthToSpacePipeline: MTLComputePipelineState

    init?(device: MTLDevice, common: UpscaleCommonPipelines) {
        self.device = device
        self.common = common
        do {
            let options = MTLCompileOptions()
            options.mathMode = .fast
            let library = try device.makeLibrary(source: Self.metalSource, options: options)
            var convs: [MTLComputePipelineState] = []
            convs.reserveCapacity(7)
            for idx in 0..<7 {
                guard let fn = library.makeFunction(name: "anime4k_conv\(idx)") else {
                    Logger.wineKit.error("Anime4K shader function missing: anime4k_conv\(idx)")
                    return nil
                }
                convs.append(try device.makeComputePipelineState(function: fn))
            }
            guard let lastFn = library.makeFunction(name: "anime4k_conv_last"),
                  let d2sFn = library.makeFunction(name: "anime4k_depth_to_space") else {
                Logger.wineKit.error("Anime4K output shader functions missing")
                return nil
            }
            self.convPipelines = convs
            self.convLastPipeline = try device.makeComputePipelineState(function: lastFn)
            self.depthToSpacePipeline = try device.makeComputePipelineState(function: d2sFn)
        } catch {
            Logger.wineKit.error("Failed to compile Anime4K Metal pipeline: \(error.localizedDescription)")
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
            slotPrefix: "a4k_in"
        ) else {
            return false
        }

        let featUsage: MTLTextureUsage = [.shaderRead, .shaderWrite]
        var features: [MTLTexture] = []
        features.reserveCapacity(7)
        for idx in 0..<7 {
            guard let tex = pool.texture(
                slot: "a4k_feat_\(idx)",
                device: device,
                width: inW,
                height: inH,
                pixelFormat: .rgba16Float,
                usage: featUsage
            ) else {
                return false
            }
            features.append(tex)
        }
        guard let convLastTex = pool.texture(
            slot: "a4k_last",
            device: device,
            width: inW,
            height: inH,
            pixelFormat: .rgba16Float,
            usage: featUsage
        ) else {
            return false
        }

        let upW = inW * 2
        let upH = inH * 2
        let exactMatch = (upW == outW && upH == outH)
        let targetForD2S: MTLTexture
        if exactMatch {
            targetForD2S = destinationTexture
        } else {
            guard let tempUp = pool.texture(
                slot: "a4k_up2x",
                device: device,
                width: upW,
                height: upH,
                pixelFormat: destinationTexture.pixelFormat,
                usage: [.shaderRead, .shaderWrite]
            ) else {
                return false
            }
            targetForD2S = tempUp
        }

        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        for idx in 0..<7 {
            encoder.setComputePipelineState(convPipelines[idx])
            encoder.setTexture(idx == 0 ? cropped : features[idx - 1], index: 0)
            encoder.setTexture(features[idx], index: 1)
            common.dispatch2D(encoder: encoder, pipeline: convPipelines[idx], width: inW, height: inH)
        }

        encoder.setComputePipelineState(convLastPipeline)
        for idx in 0..<7 {
            encoder.setTexture(features[idx], index: idx)
        }
        encoder.setTexture(convLastTex, index: 7)
        common.dispatch2D(encoder: encoder, pipeline: convLastPipeline, width: inW, height: inH)

        encoder.setComputePipelineState(depthToSpacePipeline)
        encoder.setTexture(cropped, index: 0)
        encoder.setTexture(convLastTex, index: 1)
        encoder.setTexture(targetForD2S, index: 2)
        common.dispatch2D(encoder: encoder, pipeline: depthToSpacePipeline, width: upW, height: upH)
        encoder.endEncoding()

        if !exactMatch {
            return common.resample(
                commandBuffer: commandBuffer,
                source: targetForD2S,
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


kernel void anime4k_conv0(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 result = half4x4(half4(-0.0109958h, 0.07709596h, -0.0439926h, 0.06048717h), half4(0.1164834h, -0.1168961h, 0.07298592h, -0.07880589h), half4(0.01182932h, 0.05498574h, -0.09018186h, 0.04490748h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(-1, -1));
    result += half4x4(half4(0.1813623h, -0.1475242h, 0.02572044h, -0.1763988h), half4(0.1569739h, 0.1044598h, -0.1843076h, 0.5264643h), half4(0.0475167h, -0.09730548h, 0.09740847h, -0.2961934h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(-1, 0));
    result += half4x4(half4(-0.01453476h, 0.09486465h, 0.04617393h, 0.03939195h), half4(0.09609376h, -0.06057466h, 0.04220096h, -0.3269777h), half4(0.05100643h, 0.05981845h, 0.04366627h, 0.1769983h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(-1, 1));
    result += half4x4(half4(0.04268535h, -0.08152529h, 0.1057746h, -0.036937h), half4(-0.05156231h, 0.05487277h, 0.09194519h, 0.002506664h), half4(-0.01073954h, 0.0006447402h, 0.1003822h, 0.02131141h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(0, -1));
    result += half4x4(half4(-0.5175136h, -0.400286h, 0.3469574h, 0.5933738h), half4(-0.9135768h, -0.676926h, 0.5781568h, 0.3980932h), half4(-0.1634152h, -0.2716971h, 0.1223237h, 0.4318641h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(0, 0));
    result += half4x4(half4(0.1260112h, -0.06263236h, -0.4590768h, -0.4151408h), half4(0.3330334h, -0.1929565h, -0.6333532h, -0.6552794h), half4(-0.04580992h, 0.04635153h, -0.2617334h, -0.3025266h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(0, 1));
    result += half4x4(half4(0.003033259h, 0.01210311h, 0.01053732h, -0.02038607h), half4(0.09555809h, 0.09770455h, 0.08343349h, 0.02679019h), half4(0.01943357h, -0.06171246h, -0.0001570363h, -0.03226833h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(1, -1));
    result += half4x4(half4(0.0168701h, 0.5215812h, -0.115255h, 0.02752761h), half4(-0.09045733h, 0.6131034h, -0.1575268h, 0.1905386h), half4(0.02017221h, 0.3503187h, -0.08209157h, -0.05132804h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(1, 0));
    result += half4x4(half4(0.005494087h, -0.01065632h, 0.07682753h, -0.08116042h), half4(-0.03934524h, 0.1658902h, 0.1014835h, -0.06660307h), half4(0.03494657h, -0.07885597h, 0.07422759h, 0.00162649h), half4(0.0h, 0.0h, 0.0h, 0.0h)) * sample_clamped(src, pos, int2(1, 1));
    result += half4(0.01446394h, -0.003190629h, 0.007015422h, -0.003888468h);
    dst.write(result, gid);
}

kernel void anime4k_conv1(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 z = half4(0.0h);
    half4 p00 = sample_clamped(src, pos, int2(-1, -1));
    half4 p10 = sample_clamped(src, pos, int2(0, -1));
    half4 p20 = sample_clamped(src, pos, int2(1, -1));
    half4 p01 = sample_clamped(src, pos, int2(-1, 0));
    half4 p11 = sample_clamped(src, pos, int2(0, 0));
    half4 p21 = sample_clamped(src, pos, int2(1, 0));
    half4 p02 = sample_clamped(src, pos, int2(-1, 1));
    half4 p12 = sample_clamped(src, pos, int2(0, 1));
    half4 p22 = sample_clamped(src, pos, int2(1, 1));
    half4 result = half4x4(half4(-0.08532478h, -0.1430249h, -0.01792107h, -0.003266428h), half4(-0.09841952h, 0.02418708h, 0.1070148h, 0.1411075h), half4(-0.05714981h, -0.1089717h, 0.07380363h, 0.103993h), half4(0.07914382h, 0.03219368h, -0.1834628h, -0.09723936h)) * max(p00, z);
    result += half4x4(half4(-0.03448261h, -0.1074231h, -0.04728641h, -0.08641124h), half4(-0.3389669h, -0.03653382h, -0.483376h, 0.03404094h), half4(-0.135982h, -0.0809178h, 0.08540263h, -0.01266769h), half4(-0.009171425h, -0.1200265h, -0.2053687h, -0.03214927h)) * max(p01, z);
    result += half4x4(half4(0.1868732h, 0.06627832h, 0.02432739h, 0.08816582h), half4(-0.08017908h, 0.09488853h, 0.2601823h, -0.1015044h), half4(0.1748767h, 0.3105764h, 0.1478502h, -0.09622089h), half4(-0.07537452h, -0.1384409h, -0.05810814h, 0.09907489h)) * max(p02, z);
    result += half4x4(half4(-0.04183032h, 0.1520771h, 0.005002397h, 0.3227752h), half4(-0.1616913h, -0.1198363h, -0.04068436h, -0.09672876h), half4(0.119439h, 0.1789597h, -0.204122h, 0.1900982h), half4(0.366307h, 0.06946421h, -0.5254373h, -0.118964h)) * max(p10, z);
    result += half4x4(half4(-0.3191649h, -0.9891158h, 1.072864h, -0.3928039h), half4(0.3345888h, -0.1732524h, -0.645045h, -0.2852408h), half4(-0.1451278h, 0.2499644h, -0.09837877h, 0.05468934h), half4(0.3155971h, -0.02050464h, -0.02672402h, 0.2450757h)) * max(p11, z);
    result += half4x4(half4(-0.2375983h, -0.08530173h, -0.1666579h, -0.2246375h), half4(0.1098967h, 0.1344699h, -0.04955246h, -0.02385489h), half4(-0.01245375h, 0.3833208h, 0.05758832h, 0.1528937h), half4(0.0501858h, -0.1965143h, 0.007658718h, -0.03297025h)) * max(p12, z);
    result += half4x4(half4(0.1455446h, -0.01826686h, 0.1028408h, -0.1915266h), half4(-0.01758507h, -0.05511482h, 0.06362406h, 0.02392406h), half4(-0.001897784h, -0.1031729h, 0.03287086h, -0.2008596h), half4(0.3606245h, 0.1074946h, -0.2098437h, 0.01825664h)) * max(p20, z);
    result += half4x4(half4(-0.005534592h, 0.3709197h, -0.182875h, 0.1720451h), half4(0.03015555h, -0.02326548h, 0.005861778h, -0.03176548h), half4(0.03732895h, -0.2730994h, 0.3509084h, -0.3269043h), half4(-0.02847721h, 0.3275651h, -0.159895h, 0.1215826h)) * max(p21, z);
    result += half4x4(half4(0.1087374h, 0.1958377h, 0.06039494h, 0.09410379h), half4(-0.04739245h, 0.02656124h, 0.02299h, 0.1093272h), half4(-0.01071349h, -0.02293897h, -0.04642386h, 0.2385325h), half4(-0.0319821h, 0.04696227h, 0.09081178h, -0.1100186h)) * max(p22, z);
    result += half4x4(half4(0.130127h, 0.1122893h, 0.03079028h, -0.05049948h), half4(0.1178485h, 0.08107028h, -0.07556717h, -0.15643h), half4(0.01524933h, 0.01529961h, 0.07748125h, 0.05448576h), half4(0.04485792h, 0.1216128h, -0.04829299h, -0.033995h)) * max(-p00, z);
    result += half4x4(half4(0.1293151h, 0.1511415h, 0.07051331h, 0.1124634h), half4(0.4142387h, 0.213479h, -0.5439916h, 0.07776645h), half4(0.1310933h, 0.2021147h, 0.2593279h, -0.2215733h), half4(0.02377734h, -0.01497062h, -0.1943276h, 0.1844037h)) * max(-p01, z);
    result += half4x4(half4(-0.2236546h, -0.1982908h, -0.06881161h, -0.06468993h), half4(0.1720277h, 0.004875854h, -0.09235021h, 0.189419h), half4(0.06412534h, -0.09067088h, 0.09748182h, 0.1356194h), half4(-0.05876288h, -0.0122421h, -0.05438088h, -0.1774363h)) * max(-p02, z);
    result += half4x4(half4(0.1858291h, -0.09263032h, -0.08210888h, -0.2051561h), half4(0.11484h, 0.08557595h, 0.0009253741h, -0.05120217h), half4(-0.185353h, -0.1529345h, -0.1309294h, 0.03770747h), half4(-0.02094701h, 0.1918742h, -0.1549486h, -0.04897987h)) * max(-p10, z);
    result += half4x4(half4(-0.3813163h, 0.4278787h, 0.197637h, 0.2765552h), half4(-0.08711912h, 0.07374453h, -0.064803h, 0.5983854h), half4(0.2361923h, -0.05722169h, -0.37139h, -0.2425957h), half4(0.1389072h, 0.2570633h, -0.5402141h, 0.08095518h)) * max(-p11, z);
    result += half4x4(half4(0.0991328h, -0.02265154h, -0.02914892h, -0.009812537h), half4(-0.09523686h, -0.157049h, 0.05238951h, 0.2156154h), half4(0.1950314h, -0.08572602h, 0.001652386h, 0.1412562h), half4(-0.03099983h, 0.1200971h, 0.0373512h, -0.1050438h)) * max(-p12, z);
    result += half4x4(half4(-0.1125199h, 0.1210699h, 0.01192307h, 0.3662747h), half4(0.004800994h, 0.01797255h, 0.004761366h, -0.07934206h), half4(-0.1375594h, -0.02285268h, 0.1502225h, 0.009758547h), half4(-0.1696426h, 0.00984782h, 0.07855833h, 0.03573079h)) * max(-p20, z);
    result += half4x4(half4(0.01964957h, -0.2722649h, 0.0339334h, -0.1176321h), half4(-0.009058229h, 0.04783069h, -0.01125145h, 0.136628h), half4(0.005638828h, 0.3028781h, -0.1228652h, 0.2349853h), half4(-0.009319075h, -0.444048h, 0.1617488h, -0.06367683h)) * max(-p21, z);
    result += half4x4(half4(0.02343933h, -0.01091587h, -0.05868038h, -0.2188689h), half4(-0.01075089h, -0.06671997h, 0.0602906h, -0.07903071h), half4(0.06689119h, 0.06650588h, 0.1436289h, -0.1018706h), half4(0.02264628h, -0.06940821h, -0.07761662h, 0.1109116h)) * max(-p22, z);
    result += half4(0.03201445h, -0.02082147h, 0.0826416h, -0.002838458h);
    dst.write(result, gid);
}

kernel void anime4k_conv2(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 z = half4(0.0h);
    half4 p00 = sample_clamped(src, pos, int2(-1, -1));
    half4 p10 = sample_clamped(src, pos, int2(0, -1));
    half4 p20 = sample_clamped(src, pos, int2(1, -1));
    half4 p01 = sample_clamped(src, pos, int2(-1, 0));
    half4 p11 = sample_clamped(src, pos, int2(0, 0));
    half4 p21 = sample_clamped(src, pos, int2(1, 0));
    half4 p02 = sample_clamped(src, pos, int2(-1, 1));
    half4 p12 = sample_clamped(src, pos, int2(0, 1));
    half4 p22 = sample_clamped(src, pos, int2(1, 1));
    half4 result = half4x4(half4(-0.06963679h, -0.07560548h, -0.06952208h, 0.003807803h), half4(-0.08002613h, 0.136713h, 0.08446179h, -0.03937622h), half4(0.1913655h, -0.1231745h, 0.2656633h, -0.1658301h), half4(-0.1866486h, -0.02353912h, -0.2192843h, -0.02681815h)) * max(p00, z);
    result += half4x4(half4(0.1666093h, -0.185587h, 0.3723049h, 0.1181281h), half4(-0.1409864h, 0.1465913h, -0.222179h, 0.1295224h), half4(-0.4139033h, -0.04308319h, 0.1288528h, -0.1798674h), half4(-0.2355623h, -0.08351981h, -0.4324054h, 0.01903325h)) * max(p01, z);
    result += half4x4(half4(-0.1800804h, -0.04448665h, 0.01190691h, -0.02305692h), half4(0.1813662h, -0.04723555h, -0.00501588h, -0.1482322h), half4(-0.2105281h, 0.02304773h, -0.1404063h, -0.03178526h), half4(-0.1347759h, -0.01820428h, 0.05835839h, 0.237925h)) * max(p02, z);
    result += half4x4(half4(0.07363309h, -0.06172848h, 0.03573137h, -0.005097106h), half4(-0.0128135h, -0.1723664h, 0.1697835h, 0.05578858h), half4(-0.2226319h, 0.1032451h, 0.5897167h, -0.4872246h), half4(-0.1555681h, 0.03274775h, -0.0964952h, 0.07019623h)) * max(p10, z);
    result += half4x4(half4(0.1417429h, 0.09946001h, -0.08876599h, 0.5835068h), half4(-0.02517756h, -0.4600499h, 0.3700702h, -0.1143703h), half4(-0.5164534h, -0.6046525h, 0.3885961h, -0.3284641h), half4(0.05026648h, -0.2033471h, 0.1831626h, -0.1932763h)) * max(p11, z);
    result += half4x4(half4(-0.09377763h, -0.001276201h, -0.0289919h, -0.2652383h), half4(0.2017368h, 0.03792372h, -0.03174243h, 0.07103378h), half4(-0.1076416h, -0.3075255h, 0.20557h, -0.1892279h), half4(0.08115748h, -0.02355017h, -0.07627362h, 0.1174663h)) * max(p12, z);
    result += half4x4(half4(-0.06998859h, -0.01799752h, 0.06993879h, -0.1494302h), half4(-0.1417911h, 0.1664384h, -0.1102315h, 0.08895815h), half4(-0.2407488h, 0.3277253h, -0.07435203h, -0.234528h), half4(0.03996255h, -0.07145652h, -0.02251154h, -0.04571222h)) * max(p20, z);
    result += half4x4(half4(-0.05978576h, -0.2377137h, -0.03057131h, 0.2522228h), half4(0.1066018h, 0.3439833h, 0.1451144h, -0.03867526h), half4(-0.389824h, -0.1194469h, 0.1299792h, -0.1307958h), half4(0.005729482h, 0.01265391h, -0.0636934h, 0.09632285h)) * max(p21, z);
    result += half4x4(half4(-0.04933823h, 0.0547175h, 0.05063658h, -0.1006069h), half4(0.1344485h, 0.1975294h, -0.1000681h, -0.02882951h), half4(-0.140962h, -0.07909223h, 0.09210943h, 0.01160621h), half4(-0.04052607h, -0.008347507h, 0.06956573h, -0.02810952h)) * max(p22, z);
    result += half4x4(half4(0.2191802h, -0.1111507h, 0.2262453h, -0.06889667h), half4(-0.1125631h, -0.07438075h, -0.08845448h, 0.1367241h), half4(-0.06905764h, 0.08128395h, 0.01610337h, 0.05019072h), half4(0.09691516h, 0.05845721h, 0.4886816h, 0.04112143h)) * max(-p00, z);
    result += half4x4(half4(-0.3449472h, 0.09711974h, -0.1388191h, -0.01826512h), half4(0.2785587h, -0.07030004h, 0.2954505h, 0.3721693h), half4(0.08657718h, 0.09906661h, -0.1057401h, -0.1766788h), half4(-0.1485573h, -0.1135145h, 0.6694595h, 0.1131216h)) * max(-p01, z);
    result += half4x4(half4(0.2526151h, -0.04594331h, -0.06606611h, 0.09104881h), half4(0.06857995h, -0.07528424h, -0.1766469h, 0.2157875h), half4(0.0696524h, 0.09142951h, 0.08099756h, -0.0682772h), half4(-0.001144572h, -0.1173629h, 0.2519232h, -0.1019263h)) * max(-p02, z);
    result += half4x4(half4(-0.1291352h, 0.05835703h, 0.195421h, -0.1565149h), half4(0.2877076h, 0.003384431h, -0.07831594h, 0.05285538h), half4(-0.03129588h, 0.03301088h, -0.1840882h, 0.06732994h), half4(0.2374215h, -0.1256814h, 0.2281054h, -0.1154569h)) * max(-p10, z);
    result += half4x4(half4(-0.492033h, -0.226566h, 0.1723193h, -0.5125005h), half4(-0.09742038h, 0.758559h, -0.3387505h, -0.6193586h), half4(0.1413668h, 0.2767988h, -0.05011321h, 0.3104182h), half4(-0.3647505h, -0.4874654h, 0.3233227h, 0.4579754h)) * max(-p11, z);
    result += half4x4(half4(0.4663676h, 0.1507748h, -0.2581362h, 0.1541317h), half4(-0.1716014h, 0.1425627h, -0.0745758h, -0.09929907h), half4(-0.001721446h, 0.1377834h, -0.07378213h, -0.1548966h), half4(-0.1053372h, -0.001108382h, 0.3958431h, 0.002390657h)) * max(-p12, z);
    result += half4x4(half4(0.02695942h, -0.06391859h, 0.003475262h, 0.1452193h), half4(-0.001087734h, -0.03261973h, 0.005375293h, -0.01895276h), half4(0.03381545h, -0.007652831h, 0.03414156h, 0.0460165h), half4(0.1121967h, 0.03091385h, 0.07740375h, 0.1719244h)) * max(-p20, z);
    result += half4x4(half4(0.04032604h, 0.1729073h, -0.1220239h, -0.09594783h), half4(-0.02522926h, 0.1791316h, -0.2662335h, -0.03339678h), half4(-0.03075146h, 0.009143897h, -0.01360839h, -0.138869h), half4(0.07568374h, -0.1158418h, 0.2218236h, 0.1935032h)) * max(-p21, z);
    result += half4x4(half4(0.1572602h, -0.1021569h, -0.06005746h, 0.2648704h), half4(-0.04075552h, -0.01649613h, 0.001538209h, 0.1085623h), half4(0.02679509h, 0.0441233h, -0.08754318h, -0.0460157h), half4(0.04842202h, 0.1410735h, 0.07986661h, 0.1047697h)) * max(-p22, z);
    result += half4(0.0766796h, 0.08115133h, -0.05703058h, 0.1402571h);
    dst.write(result, gid);
}

kernel void anime4k_conv3(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 z = half4(0.0h);
    half4 p00 = sample_clamped(src, pos, int2(-1, -1));
    half4 p10 = sample_clamped(src, pos, int2(0, -1));
    half4 p20 = sample_clamped(src, pos, int2(1, -1));
    half4 p01 = sample_clamped(src, pos, int2(-1, 0));
    half4 p11 = sample_clamped(src, pos, int2(0, 0));
    half4 p21 = sample_clamped(src, pos, int2(1, 0));
    half4 p02 = sample_clamped(src, pos, int2(-1, 1));
    half4 p12 = sample_clamped(src, pos, int2(0, 1));
    half4 p22 = sample_clamped(src, pos, int2(1, 1));
    half4 result = half4x4(half4(-0.1803833h, 0.2183097h, -0.1001942h, -0.02274557h), half4(-0.1494461h, -0.1566916h, 0.4636113h, -0.07289843h), half4(0.02976627h, -0.09000817h, 0.113061h, 0.05635241h), half4(0.01276296h, -0.02268896h, 0.01629751h, 0.06111464h)) * max(p00, z);
    result += half4x4(half4(0.02433802h, -0.1000401h, -0.1370906h, -0.0851965h), half4(0.239271h, -0.02434979h, -0.165748h, 0.08468635h), half4(-0.0478856h, 0.09688507h, -0.1273392h, 0.06980246h), half4(0.1148073h, 0.01466935h, -0.07505829h, 0.04676309h)) * max(p01, z);
    result += half4x4(half4(0.05420349h, 0.01188163h, -0.03611502h, -0.0686298h), half4(-0.1368225h, -0.1567803h, 0.05705013h, -0.03368558h), half4(0.1301103h, 0.03339104h, -0.09841339h, -0.02705776h), half4(-0.1870113h, 0.2085255h, -0.136609h, 0.0005817616h)) * max(p02, z);
    result += half4x4(half4(-0.08077834h, 0.3595229h, -0.07647382h, -0.0033231h), half4(0.1392913h, -0.09155619h, 0.141281h, 0.1600598h), half4(0.1816122h, -0.09485738h, 0.002911807h, 0.05268275h), half4(0.03242074h, 0.08299826h, 0.07379615h, -0.06446532h)) * max(p10, z);
    result += half4x4(half4(-0.3665502h, 0.4606936h, 0.1907365h, 0.3165526h), half4(-0.006838053h, -0.579939h, 0.08912633h, -0.1402122h), half4(-0.3437716h, 0.1671432h, 0.1770594h, -0.2241849h), half4(-0.3883696h, -0.2302651h, 0.2581861h, 0.2198307h)) * max(p11, z);
    result += half4x4(half4(0.0992383h, -0.01425787h, -0.02389644h, 0.1986823h), half4(0.0408007h, 0.07995299h, 0.1610287h, -0.1166825h), half4(0.2245828h, -0.05587917h, 0.1937361h, -0.01620209h), half4(-0.2510614h, 0.1563449h, 0.1162489h, -0.2930768h)) * max(p12, z);
    result += half4x4(half4(0.02461694h, 0.3624825h, -0.147791h, -0.01989428h), half4(-0.007111256h, 0.01064156h, -0.09541178h, 0.2123623h), half4(0.009501827h, 0.08132797h, -0.139839h, 0.02720761h), half4(0.03844437h, -0.01399582h, -0.1624219h, 0.03294123h)) * max(p20, z);
    result += half4x4(half4(0.01316989h, -0.181241h, -0.1350351h, -0.06099072h), half4(0.07422735h, -0.2090618h, -0.04900567h, 0.08739405h), half4(-0.03175877h, -0.1978915h, 0.2309444h, 0.5451261h), half4(0.2133856h, -0.01120567h, -0.2372789h, -0.2953387h)) * max(p21, z);
    result += half4x4(half4(-0.001025577h, -0.07168225h, -0.03356883h, 0.2216165h), half4(-0.08729342h, 0.1135045h, 0.1365358h, 0.06122642h), half4(-0.1307435h, 0.05842582h, 0.03846061h, 0.2749964h), half4(-0.01281484h, 0.08588585h, -0.03815199h, -0.1796081h)) * max(p22, z);
    result += half4x4(half4(0.197289h, -0.04072494h, -0.1827024h, 0.04673519h), half4(0.03507326h, 0.1198672h, -0.1269199h, 0.1811975h), half4(-0.05289502h, 0.1134876h, -0.04378705h, 0.004703516h), half4(0.006752757h, -0.06939761h, -0.009801806h, -0.07564048h)) * max(-p00, z);
    result += half4x4(half4(0.05173523h, 0.1732299h, -0.106729h, 0.0320877h), half4(-0.4913656h, 0.2102274h, 0.4392028h, 0.05910803h), half4(0.08349019h, -0.1651787h, 0.1543684h, -0.1075667h), half4(0.02274162h, -0.2669384h, 0.3645307h, 0.01787483h)) * max(-p01, z);
    result += half4x4(half4(0.03446406h, 0.01492915h, 0.05422742h, 0.1416737h), half4(-0.002363071h, -0.08904212h, 0.1191804h, -0.0345396h), half4(0.06048089h, -0.06807333h, 0.1444778h, 0.03526055h), half4(0.09979546h, -0.1924939h, 0.1459611h, -0.1206967h)) * max(-p02, z);
    result += half4x4(half4(-0.04427228h, -0.2367347h, 0.0103571h, -0.2907043h), half4(-0.06845721h, -0.07898402h, 0.06867713h, -0.05816383h), half4(-0.1215462h, 0.08430951h, 0.1922373h, 0.03010806h), half4(-0.4308175h, -0.3871565h, -0.02224065h, -0.1540368h)) * max(-p10, z);
    result += half4x4(half4(0.4688531h, -0.3342139h, -0.6695223h, -0.4184116h), half4(0.3031792h, 0.2424475h, -0.1047785h, -0.1865629h), half4(0.06261881h, -0.4405616h, 0.2423399h, 0.4007061h), half4(0.8144053h, 0.1130521h, -0.8826317h, -0.02347803h)) * max(-p11, z);
    result += half4x4(half4(-0.07879348h, -0.02437803h, -0.04188378h, -0.1703098h), half4(0.2322912h, -0.01123711h, 0.1205809h, 0.2076627h), half4(-0.3651957h, 0.09599417h, -0.1271098h, 0.06990154h), half4(0.2116125h, 0.04100254h, -0.3604627h, 0.007304667h)) * max(-p12, z);
    result += half4x4(half4(0.1087389h, 0.003872542h, -0.1347656h, -0.03606881h), half4(-0.05463746h, 0.02304618h, 0.04707738h, -0.2856381h), half4(0.07124422h, 0.01086655h, 0.2048455h, -0.008342406h), half4(-0.4366025h, -0.04105554h, 0.3353601h, -0.06002221h)) * max(-p20, z);
    result += half4x4(half4(0.1966458h, 0.00163028h, -0.2571264h, -0.09639119h), half4(-0.006955351h, 0.1088213h, 0.1107341h, 0.0626978h), half4(-0.1074494h, 0.1736166h, 0.6429869h, -0.3984631h), half4(-0.26303h, 0.04871095h, 0.4038751h, 0.4299715h)) * max(-p21, z);
    result += half4x4(half4(0.1894862h, 0.2408673h, -0.06447498h, -0.1106971h), half4(0.1279659h, -0.1343812h, -0.02843812h, 0.125883h), half4(0.01815382h, -0.2194229h, 0.02039084h, -0.2279763h), half4(-0.1082129h, -0.1717509h, 0.1220169h, 0.2069954h)) * max(-p22, z);
    result += half4(-0.05101961h, -0.06074065h, -0.02446577h, 0.05847163h);
    dst.write(result, gid);
}

kernel void anime4k_conv4(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 z = half4(0.0h);
    half4 p00 = sample_clamped(src, pos, int2(-1, -1));
    half4 p10 = sample_clamped(src, pos, int2(0, -1));
    half4 p20 = sample_clamped(src, pos, int2(1, -1));
    half4 p01 = sample_clamped(src, pos, int2(-1, 0));
    half4 p11 = sample_clamped(src, pos, int2(0, 0));
    half4 p21 = sample_clamped(src, pos, int2(1, 0));
    half4 p02 = sample_clamped(src, pos, int2(-1, 1));
    half4 p12 = sample_clamped(src, pos, int2(0, 1));
    half4 p22 = sample_clamped(src, pos, int2(1, 1));
    half4 result = half4x4(half4(-0.1453313h, 0.07266841h, 0.1323801h, -0.233285h), half4(0.03151624h, 0.05847127h, -0.06394412h, 0.09075274h), half4(-0.004235914h, 0.1235729h, -0.04377495h, 0.001174348h), half4(0.05412243h, -0.08146249h, 0.04002749h, -0.03287628h)) * max(p00, z);
    result += half4x4(half4(-0.03697239h, -0.1523807h, -0.3453321h, -0.3602513h), half4(0.07597202h, -0.02368151h, -0.3889606h, 0.3460708h), half4(0.3133179h, -0.2171231h, -0.4210954h, 0.2145053h), half4(0.1522683h, 0.2532628h, 0.4532706h, -0.3350824h)) * max(p01, z);
    result += half4x4(half4(0.01901841h, -0.3306056h, -0.09260122h, 0.1497054h), half4(0.1441509h, -0.1922843h, -0.03277199h, 0.263316h), half4(0.05298126h, -0.06627376h, -0.08634131h, 0.03870622h), half4(0.1340394h, 0.0h, 0.04900281h, -0.1271919h)) * max(p02, z);
    result += half4x4(half4(0.175274h, -0.003525491h, -0.04795911h, -0.4526988h), half4(-0.07510284h, 0.00132568h, -0.07539148h, 0.2422063h), half4(-0.08708839h, -0.1449403h, -0.1708572h, -0.09979732h), half4(0.006851554h, -0.08918779h, 0.2716472h, -0.1702649h)) * max(p10, z);
    result += half4x4(half4(0.3184837h, 0.4898325h, -0.4414029h, -0.6517415h), half4(-0.004199057h, 0.1949471h, 0.5196497h, -0.02711859h), half4(0.03250907h, -0.2390036h, -0.1448924h, 0.363143h), half4(-0.2316854h, -0.2096059h, 0.6147146h, 0.1240128h)) * max(p11, z);
    result += half4x4(half4(-0.2431741h, 0.2156091h, 0.1556403h, 0.1160684h), half4(-0.150398h, -0.595789h, 0.1410095h, -0.02619448h), half4(0.3723746h, -0.4947209h, -0.1521533h, -0.3882006h), half4(-0.2508945h, -0.2964385h, -0.09513793h, 0.01977946h)) * max(p12, z);
    result += half4x4(half4(0.1249854h, 0.0710632h, -0.2501237h, -0.2272255h), half4(-0.08647026h, 0.1227789h, 0.0110251h, -0.1216839h), half4(-0.1348957h, 0.01670819h, -0.1558387h, -0.05712495h), half4(0.1216943h, 0.01980373h, 0.06952334h, -0.03298586h)) * max(p20, z);
    result += half4x4(half4(0.2879488h, 0.3378379h, -0.1446955h, -0.08178049h), half4(-0.5032061h, -0.06760161h, -0.06847453h, -0.02164885h), half4(-0.3429577h, 0.1507186h, -0.06619896h, -0.08446506h), half4(0.3190983h, 0.01541466h, 0.1493032h, -0.1129577h)) * max(p21, z);
    result += half4x4(half4(0.2453061h, 0.2552601h, 0.09971985h, -0.07749641h), half4(-0.2361951h, -0.07997673h, 0.03617294h, 0.02959561h), half4(-0.4498983h, -0.01407349h, -0.2058701h, 0.06396779h), half4(0.1262825h, 0.02743318h, 0.1446933h, 0.01153801h)) * max(p22, z);
    result += half4x4(half4(-0.03857245h, -0.02310861h, -0.03948127h, -0.01216002h), half4(-0.004521989h, -0.02866586h, 0.04295255h, 0.1058026h), half4(0.05439479h, -0.07226188h, 0.1103024h, 0.08934696h), half4(0.09133867h, 0.01754737h, 0.09761319h, 0.05491059h)) * max(-p00, z);
    result += half4x4(half4(-0.09972817h, 0.05773039h, 0.1266583h, 0.3286137h), half4(-0.1618606h, 0.0745509h, 0.2394045h, -0.08687853h), half4(-0.03440491h, -0.05843572h, 0.0684561h, -0.1355754h), half4(0.1924867h, -0.6037219h, 0.1258395h, 0.4388962h)) * max(-p01, z);
    result += half4x4(half4(0.1034111h, 0.06111322h, 0.08773817h, -0.08250435h), half4(-0.1661208h, 0.2681751h, 0.0197377h, -0.1712232h), half4(-0.135949h, 0.3048101h, 0.08780301h, 0.1137385h), half4(0.01319219h, -0.2702206h, 0.355299h, -0.1532145h)) * max(-p02, z);
    result += half4x4(half4(-0.03283566h, 0.1112306h, -0.1132245h, -0.1730065h), half4(0.04680824h, 0.1284929h, 0.1726988h, -0.04867138h), half4(0.05189037h, -0.009078046h, 0.2210505h, 0.01300814h), half4(-0.009738674h, 0.1539174h, 0.2096956h, 0.1418917h)) * max(-p10, z);
    result += half4x4(half4(-0.4737775h, 0.3038031h, 0.1860481h, 0.1931698h), half4(-0.2964668h, -0.1228791h, -0.7107761h, 0.2661942h), half4(-0.3392302h, 0.1920072h, 0.01378628h, -0.1749696h), half4(0.07932504h, -0.3694445h, 0.005448615h, -0.3301826h)) * max(-p11, z);
    result += half4x4(half4(0.149038h, -0.02804318h, 0.0h, 0.02123203h), half4(0.1602506h, 0.1474688h, -0.2283163h, -0.1217735h), half4(0.03877877h, 0.3218817h, -0.0420177h, 0.2715594h), half4(0.1792061h, 0.04099755h, 0.2852752h, 0.07462338h)) * max(-p12, z);
    result += half4x4(half4(0.05701928h, -0.1127419h, 0.03036121h, 0.1456786h), half4(0.05626532h, -0.01573537h, -0.06707608h, 0.01665726h), half4(0.09829025h, -0.02679506h, 0.0230422h, 0.09438241h), half4(-0.02548307h, -0.05278701h, 0.1973028h, 0.0212181h)) * max(-p20, z);
    result += half4x4(half4(0.1986821h, -0.01531125h, 0.1085968h, -0.03545636h), half4(0.003360982h, 0.05796161h, -0.01372621h, 0.1017424h), half4(0.3335722h, 0.1446808h, 0.2971153h, -0.2466257h), half4(-0.119015h, -0.1899639h, 0.112467h, -0.003537401h)) * max(-p21, z);
    result += half4x4(half4(-0.05602109h, -0.1553952h, 0.01073094h, 0.0571165h), half4(-0.02037749h, 0.08421066h, -0.02823535h, 0.105747h), half4(0.05692527h, 0.07922333h, -0.090088h, 0.1615985h), half4(-0.004430157h, -0.08994564h, 0.02417662h, -0.04184413h)) * max(-p22, z);
    result += half4(0.001529258h, -0.04362521h, -0.09429898h, -0.06280405h);
    dst.write(result, gid);
}

kernel void anime4k_conv5(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 z = half4(0.0h);
    half4 p00 = sample_clamped(src, pos, int2(-1, -1));
    half4 p10 = sample_clamped(src, pos, int2(0, -1));
    half4 p20 = sample_clamped(src, pos, int2(1, -1));
    half4 p01 = sample_clamped(src, pos, int2(-1, 0));
    half4 p11 = sample_clamped(src, pos, int2(0, 0));
    half4 p21 = sample_clamped(src, pos, int2(1, 0));
    half4 p02 = sample_clamped(src, pos, int2(-1, 1));
    half4 p12 = sample_clamped(src, pos, int2(0, 1));
    half4 p22 = sample_clamped(src, pos, int2(1, 1));
    half4 result = half4x4(half4(0.06051604h, -0.02815264h, -0.2141812h, 0.1303212h), half4(0.4256598h, -0.09571944h, -0.3449451h, 0.30004h), half4(-0.07324573h, -0.02865914h, 0.003210514h, -0.05009555h), half4(-0.04897123h, 0.04814533h, 0.002843805h, -0.04622443h)) * max(p00, z);
    result += half4x4(half4(-0.07495975h, 0.01871486h, 0.2122968h, -0.1361489h), half4(0.7998865h, -0.0697328h, 0.3823299h, 0.2416511h), half4(0.2594748h, -0.0009418982h, -0.1736992h, 0.1000777h), half4(0.0241176h, 0.02861181h, 0.150908h, -0.06344829h)) * max(p01, z);
    result += half4x4(half4(-0.07982219h, 0.0900347h, 0.007609254h, -0.003479125h), half4(0.01361178h, -0.1356062h, 0.09685799h, 0.06276075h), half4(0.134693h, -0.1437044h, -0.251757h, -0.001613812h), half4(-0.00756729h, -0.1332573h, -0.06110045h, 0.005974338h)) * max(p02, z);
    result += half4x4(half4(-0.03901843h, -0.1966846h, -0.4301853h, 0.3188625h), half4(0.4965479h, 0.1145699h, 0.1911038h, 0.2734354h), half4(0.0707728h, -0.11877h, -0.258277h, 0.3701287h), half4(0.1474777h, 0.07056952h, -0.1496573h, 0.06159541h)) * max(p10, z);
    result += half4x4(half4(0.506543h, -0.1626877h, 0.455319h, -0.0702646h), half4(0.7010217h, -0.1404168h, 0.7018486h, 0.4817842h), half4(-0.3389246h, -0.1446309h, 0.1376321h, -1.125907h), half4(0.4772202h, 0.3835261h, -0.04293366h, -0.5604627h)) * max(p11, z);
    result += half4x4(half4(0.1760694h, 0.1589737h, 0.1349932h, 0.2924148h), half4(-0.03282447h, 0.1112866h, -0.2220442h, -0.05180373h), half4(0.01319533h, -0.4204079h, -0.3950585h, 0.7074584h), half4(0.3864692h, -0.1908077h, -0.1517183h, -0.1074283h)) * max(p12, z);
    result += half4x4(half4(-0.03927833h, 0.1842181h, -0.04494854h, 0.07902063h), half4(-0.2149251h, 0.09913459h, -0.09743655h, -0.2689932h), half4(-0.002695496h, -0.07554527h, -0.2237337h, 0.1783056h), half4(-0.04799482h, -0.06789183h, -0.06755918h, -0.1044521h)) * max(p20, z);
    result += half4x4(half4(-0.0493473h, -0.3041179h, -0.05643969h, -0.06582185h), half4(-0.2130985h, 0.1006709h, -0.2296619h, -0.04595411h), half4(0.1272806h, -0.250819h, -0.09469938h, -0.4036555h), half4(0.0608545h, -0.6437324h, -0.2152226h, -0.6683476h)) * max(p21, z);
    result += half4x4(half4(0.06348102h, 0.1174431h, -0.0433301h, 0.3381793h), half4(-0.06679828h, -0.232073h, -0.101889h, -0.1059051h), half4(0.05878086h, 0.04729234h, -0.118347h, 0.1007613h), half4(-0.03664166h, 0.3020071h, -0.0002892557h, -0.1030376h)) * max(p22, z);
    result += half4x4(half4(-0.108426h, 0.04205576h, 0.2970297h, -0.07409644h), half4(-0.03016446h, -0.01209874h, -0.06396587h, -0.08787527h), half4(0.05185492h, 0.1299751h, 0.114685h, 0.1502238h), half4(0.007814715h, 0.01451745h, 0.02548476h, 0.01078619h)) * max(-p00, z);
    result += half4x4(half4(-0.2922939h, 0.04026566h, -0.1537682h, 0.0755792h), half4(-0.05593569h, -0.04540534h, 0.120992h, 0.1571252h), half4(0.1784171h, 0.04673325h, 0.1455051h, 0.08603346h), half4(-0.04978601h, 0.06121843h, -0.1627383h, -0.1385775h)) * max(-p01, z);
    result += half4x4(half4(0.06903744h, 0.2628764h, -0.1358284h, -0.3567858h), half4(-0.1382103h, -0.01938144h, -0.1957054h, -0.09298511h), half4(0.08965436h, 0.09745909h, 0.200551h, 0.02496757h), half4(0.08144204h, 0.004633625h, 0.1280983h, -0.009431525h)) * max(-p02, z);
    result += half4x4(half4(0.09784006h, 0.01072935h, 0.04664321h, -0.1109265h), half4(-0.2155622h, 0.0001630063h, 0.1221753h, 0.1500439h), half4(0.01386436h, 0.2476781h, 0.1386559h, 0.01554245h), half4(-0.1450483h, -0.1568878h, -0.06195043h, -0.1374598h)) * max(-p10, z);
    result += half4x4(half4(0.01899132h, 0.5540196h, 0.1170987h, -0.02844218h), half4(-0.4603534h, -0.1021554h, -0.6019393h, 0.4788232h), half4(-0.2334699h, 0.03720013h, 0.2281494h, -0.08231696h), half4(-0.3643001h, -0.01115276h, 0.4875221h, 0.2979622h)) * max(-p11, z);
    result += half4x4(half4(-0.07258066h, -0.02322254h, 0.2323042h, -0.303173h), half4(0.03942911h, -0.06899803h, 0.2377858h, 0.07418621h), half4(-0.1744374h, 0.3338775h, 0.007354842h, -0.1234476h), half4(-0.1745315h, 0.1107178h, -0.1194962h, -0.2283245h)) * max(-p12, z);
    result += half4x4(half4(-0.02490923h, -0.0308135h, 0.1217062h, -0.1329876h), half4(0.0458282h, -0.1532345h, -0.06633672h, 0.2359109h), half4(0.04964077h, 0.1409149h, 0.03834372h, -0.02978081h), half4(0.05762822h, -0.04893067h, -0.02434709h, 0.07109019h)) * max(-p20, z);
    result += half4x4(half4(-0.1603917h, 0.3004474h, -0.1727823h, 0.1367792h), half4(0.1883861h, 0.1505455h, 0.3290148h, -0.1288333h), half4(0.2637824h, -0.05119892h, 0.3453352h, 0.251805h), half4(0.1945218h, 0.0843233h, -0.08029368h, 0.398779h)) * max(-p21, z);
    result += half4x4(half4(-0.07097129h, -0.2649242h, -0.05503232h, -0.0935161h), half4(-0.1179506h, 0.04086253h, -0.07989471h, 0.05968655h), half4(0.09378249h, 0.4585185h, 0.2510942h, 0.1959915h), half4(0.01976508h, -0.02920918h, -0.04125142h, -0.1385911h)) * max(-p22, z);
    result += half4(0.04400571h, -0.04015565h, 0.01405295h, 0.05474095h);
    dst.write(result, gid);
}

kernel void anime4k_conv6(
    texture2d<half, access::read> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    int2 pos = int2(gid);
    half4 z = half4(0.0h);
    half4 p00 = sample_clamped(src, pos, int2(-1, -1));
    half4 p10 = sample_clamped(src, pos, int2(0, -1));
    half4 p20 = sample_clamped(src, pos, int2(1, -1));
    half4 p01 = sample_clamped(src, pos, int2(-1, 0));
    half4 p11 = sample_clamped(src, pos, int2(0, 0));
    half4 p21 = sample_clamped(src, pos, int2(1, 0));
    half4 p02 = sample_clamped(src, pos, int2(-1, 1));
    half4 p12 = sample_clamped(src, pos, int2(0, 1));
    half4 p22 = sample_clamped(src, pos, int2(1, 1));
    half4 result = half4x4(half4(-0.01423604h, -0.003143174h, -0.1551387h, 0.1251512h), half4(-0.2852887h, 0.3616199h, 0.1575074h, -0.1711147h), half4(0.1379259h, -0.0657419h, -0.1747155h, 0.1465047h), half4(0.0341692h, -0.01915757h, 0.2352066h, -0.2035816h)) * max(p00, z);
    result += half4x4(half4(0.02015035h, 0.1299337h, 0.1119967h, -0.09854378h), half4(0.5001741h, 0.03462961h, 0.2491974h, 0.08505297h), half4(-0.2090209h, -0.2414138h, -0.1536038h, 0.0499748h), half4(-0.03715742h, -0.04851019h, 0.2010603h, -0.1184804h)) * max(p01, z);
    result += half4x4(half4(0.0867985h, -0.009607818h, 0.03481212h, -0.005187592h), half4(0.0351509h, 0.021755h, -0.04996161h, -0.0412317h), half4(0.002054555h, 0.01573075h, -0.07507172h, 0.01859752h), half4(-0.02393343h, 0.07624775h, 0.03892451h, -0.002557418h)) * max(p02, z);
    result += half4x4(half4(0.03572546h, 0.06809103h, 0.5192699h, -0.3998315h), half4(-0.1640283h, -0.1243394h, -0.2592292h, 0.2828592h), half4(0.1595999h, -0.2351732h, 0.2650535h, -0.3019379h), half4(-0.1146833h, 0.05077776h, -0.5189425h, 0.4408367h)) * max(p10, z);
    result += half4x4(half4(-0.2704208h, 0.2224394h, 0.1490247h, 0.3842856h), half4(0.4661217h, 0.5169912h, -0.223305h, -0.1130029h), half4(-0.3614135h, 0.0668681h, 0.2984152h, 0.1275798h), half4(-0.2412142h, 0.2952039h, -0.4510917h, -0.3822957h)) * max(p11, z);
    result += half4x4(half4(0.265435h, -0.05742226h, -0.0521039h, -0.01312431h), half4(-0.1435839h, -0.04024543h, 0.07665455h, -0.01230187h), half4(-0.1875276h, -0.03913891h, 0.03820581h, -0.006583095h), half4(-0.2555091h, -0.2572533h, -0.1245421h, -0.005893692h)) * max(p12, z);
    result += half4x4(half4(-0.001894657h, 0.01974602h, -0.1308079h, 0.1145063h), half4(-0.01374384h, -0.02717979h, -0.144251h, 0.07109661h), half4(0.02370379h, 0.08690552h, 0.03151253h, 0.01324741h), half4(0.04101862h, 0.04548913h, 0.2718715h, -0.200083h)) * max(p20, z);
    result += half4x4(half4(-0.07683045h, 0.1165295h, 0.5068201h, -0.3082819h), half4(0.05861505h, -0.006765798h, -0.05752271h, 0.04998134h), half4(-0.006897243h, -0.2176343h, 0.1689605h, -0.2117619h), half4(-0.0612271h, 0.03566485h, 0.08901554h, -0.05098062h)) * max(p21, z);
    result += half4x4(half4(0.02327798h, 0.07662976h, 0.03481198h, -0.03238033h), half4(-0.002188102h, -0.03099738h, -0.06967294h, 0.04040273h), half4(-0.1217442h, 0.1041731h, 0.09862539h, 0.02055755h), half4(-0.02228659h, 0.1028776h, -0.02169493h, 0.07542515h)) * max(p22, z);
    result += half4x4(half4(0.1240692h, -0.08579466h, -0.07816314h, 0.1133285h), half4(-0.03468263h, -0.1103828h, 0.04750615h, -0.09610072h), half4(0.0395884h, -0.1514967h, -0.05529172h, 0.03430432h), half4(-0.02252023h, -0.05023852h, -0.2674731h, 0.2188652h)) * max(-p00, z);
    result += half4x4(half4(-0.1948599h, -0.149469h, -0.3954884h, 0.1804291h), half4(-0.007919619h, 0.198265h, 0.2378909h, 0.009140256h), half4(0.1185775h, 0.1821567h, 0.1360629h, -0.09209675h), half4(-0.08067855h, -0.02043114h, -0.07728839h, -0.05135354h)) * max(-p01, z);
    result += half4x4(half4(-0.07616472h, -0.003280038h, -0.04565767h, -0.03914433h), half4(-0.3778649h, -0.08877774h, 0.05357911h, -0.0708864h), half4(0.0113118h, 0.107276h, 0.01323615h, 0.009832061h), half4(0.08292063h, 0.1225881h, 0.0005569043h, -0.009806432h)) * max(-p02, z);
    result += half4x4(half4(-0.2806292h, 0.1594688h, -0.1021801h, -0.06471589h), half4(-0.2699948h, 0.2123029h, -0.1424391h, 0.2555922h), half4(-0.09608517h, 0.2633941h, 0.2089123h, -0.2353849h), half4(0.3395824h, -0.1256919h, 0.4328988h, -0.3346204h)) * max(-p10, z);
    result += half4x4(half4(0.1626529h, 0.2625464h, -0.3445289h, 0.2233622h), half4(0.1385001h, -0.4299986h, -0.5385177h, -0.1103598h), half4(0.51662h, -0.7823873h, -0.09422375h, 0.8375948h), half4(0.4446854h, 0.1430136h, 0.1089061h, 1.159614h)) * max(-p11, z);
    result += half4x4(half4(-0.7375763h, -0.1236961h, 0.2352307h, 0.006587637h), half4(-0.1544538h, 0.2275728h, 0.05281953h, 0.1018391h), half4(-0.07912228h, -0.1699889h, -0.1336022h, 0.01434818h), half4(-0.1777857h, -0.410473h, 0.1024138h, -0.08526306h)) * max(-p12, z);
    result += half4x4(half4(0.1471295h, 0.0489957h, 0.05299946h, -0.06817572h), half4(0.1498064h, -0.07982533h, 0.4035406h, -0.3178972h), half4(-0.1998377h, 0.00955295h, -0.3231841h, 0.308982h), half4(-0.03957173h, -0.0262034h, -0.1629209h, 0.08574385h)) * max(-p20, z);
    result += half4x4(half4(-0.6353329h, -0.5600078h, -0.1727974h, 0.1819817h), half4(-0.1955581h, 0.05653838h, 0.343659h, -0.07799055h), half4(0.1901135h, -0.1395275h, 0.0291961h, -0.1959676h), half4(-0.06919604h, -0.1740266h, 0.07948411h, -0.01622696h)) * max(-p21, z);
    result += half4x4(half4(0.2559286h, 0.08349863h, -0.2851581h, 0.1078975h), half4(0.004396295h, 0.07085363h, 0.04872418h, -0.02513144h), half4(-0.004944087h, -0.03309439h, -0.03293581h, 0.04266025h), half4(0.2002693h, 0.0927841h, -0.006839351h, -0.01301229h)) * max(-p22, z);
    result += half4(0.02021373h, 0.001403741h, 0.001271871h, 0.01727849h);
    dst.write(result, gid);
}

kernel void anime4k_conv_last(
    texture2d<half, access::read> t0 [[texture(0)]],
    texture2d<half, access::read> t1 [[texture(1)]],
    texture2d<half, access::read> t2 [[texture(2)]],
    texture2d<half, access::read> t3 [[texture(3)]],
    texture2d<half, access::read> t4 [[texture(4)]],
    texture2d<half, access::read> t5 [[texture(5)]],
    texture2d<half, access::read> t6 [[texture(6)]],
    texture2d<half, access::write> dst [[texture(7)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    half4 z = half4(0.0h);
    half4 v0 = t0.read(gid);
    half4 v1 = t1.read(gid);
    half4 v2 = t2.read(gid);
    half4 v3 = t3.read(gid);
    half4 v4 = t4.read(gid);
    half4 v5 = t5.read(gid);
    half4 v6 = t6.read(gid);
    half4 result = half4x4(half4(-0.006771182h, 0.08160003h, 0.0247279h, 0.03084815h), half4(-0.02697742h, -0.02120602h, -0.02507861h, -0.02985216h), half4(-0.01162748h, -0.01274297h, 0.0227368h, -0.002881582h), half4(-0.007515677h, 0.0172887h, -0.02325921h, 0.009608947h)) * max(v0, z);
    result += half4x4(half4(-0.02866011h, -0.01401521h, -0.02783867h, -0.01317192h), half4(0.002943543h, 0.02704764h, -0.01747835h, 0.02283488h), half4(-0.03757285h, -0.003404407h, -0.01490293h, -0.0133623h), half4(0.009827443h, -0.01574215h, -0.007479541h, -0.002226662h)) * max(-v0, z);
    result += half4x4(half4(-0.07579662h, -0.03975419h, -0.06602661h, -0.04681685h), half4(0.1099032h, 0.0439567h, 0.07310983h, 0.04680284h), half4(-0.06896613h, -0.008838632h, -0.04458493h, -0.01319039h), half4(-0.002115292h, -0.04503326h, 0.02706193h, -0.0283341h)) * max(v1, z);
    result += half4x4(half4(0.1545821h, 0.05977h, 0.09327123h, -0.02878273h), half4(0.02346h, -0.1539038h, -0.134329h, -0.1127775h), half4(0.07276463h, -0.002046334h, 0.03473647h, -0.001208604h), half4(-0.05847183h, -0.02995232h, 0.05296938h, 0.09590908h)) * max(-v1, z);
    result += half4x4(half4(-0.07476772h, -0.01657461h, 0.04131183h, 0.01733568h), half4(0.009654406h, 0.07218353h, -0.002266456h, 0.0868737h), half4(9.310129e-05h, 0.005641696h, -0.004188391h, 0.02313209h), half4(-0.05183336h, -0.02582587h, -0.03684392h, -0.007572922h)) * max(v2, z);
    result += half4x4(half4(0.00878842h, 0.03869637h, -0.03575952h, 0.003345386h), half4(-0.06418426h, -0.0345683h, -0.06672922h, -0.0686381h), half4(-0.06794392h, -0.1068591h, 0.04679947h, -0.01253564h), half4(0.006932529h, -0.007783515h, 0.1091239h, 0.1380439h)) * max(-v2, z);
    result += half4x4(half4(-0.03160699h, 0.050473h, -0.09030729h, 0.0649397h), half4(0.114665h, 0.1791287h, -0.008185131h, 0.05224457h), half4(0.05163274h, 0.06194149h, 0.06546816h, 0.1217425h), half4(-0.05104755h, -0.01819398h, -0.03219665h, -0.03529279h)) * max(v3, z);
    result += half4x4(half4(0.01361274h, -0.002410031h, -0.0686112h, -0.07369285h), half4(-0.01964754h, -0.06694476h, -0.01001287h, -0.06785739h), half4(-0.06224656h, -0.08731341h, -0.04427819h, -0.09368995h), half4(0.05255501h, 0.1360496h, 0.05645059h, 0.08763303h)) * max(-v3, z);
    result += half4x4(half4(0.04218486h, -0.05028401h, 0.05908658h, -0.03545452h), half4(0.02773785h, 0.004307405h, 0.001100176h, -0.07302667h), half4(-0.04094988h, 0.04406156h, -0.009812515h, 0.06841999h), half4(-0.06612581h, 0.03722398h, -0.07759491h, -0.04356598h)) * max(v4, z);
    result += half4x4(half4(-0.02755825h, 0.01424847h, -0.01981302h, -0.05810747h), half4(-0.01671766h, -0.02042434h, 0.00536251h, -0.009917319h), half4(0.01367877h, 0.01133408h, 0.006178711h, -0.036084h), half4(-0.02017971h, -0.01131054h, 0.05482705h, -0.0008278952h)) * max(-v4, z);
    result += half4x4(half4(0.02869003h, -0.01207962h, 0.1193141h, -0.04853378h), half4(0.06933699h, 0.004985282h, 0.01377447h, 0.03523338h), half4(-0.07384821h, 0.0003354423h, -0.00591718h, -0.04503906h), half4(0.08727279h, 0.005138857h, -0.1772447h, 0.05578206h)) * max(v5, z);
    result += half4x4(half4(-0.2074439h, 0.2434833h, -0.3145766h, 0.1702649h), half4(-0.02287081h, -0.01648648h, -0.05912279h, -0.01255537h), half4(-0.06600469h, 0.03182394h, 0.1628532h, -0.1221846h), half4(-0.318162h, 0.007928748h, 0.4318022h, -0.01594902h)) * max(-v5, z);
    result += half4x4(half4(0.1636317h, 0.1478168h, -0.2377973h, -0.1571377h), half4(-0.09038187h, 0.004650429h, 0.033955h, -0.05142145h), half4(0.04673554h, 0.006827522h, -0.121338h, 0.1267182h), half4(0.158333h, -0.1858712h, -0.1942371h, 0.1733604h)) * max(v6, z);
    result += half4x4(half4(-0.01814557h, -0.01555052h, 0.04441038h, 0.04601649h), half4(0.08402137h, 0.05327457h, -0.008270992h, -0.04543554h), half4(0.07185879h, -0.131923h, 0.2672144h, -0.2674533h), half4(-0.07093472h, 0.04270153h, 0.1379367h, -0.09562144h)) * max(-v6, z);
    result += half4(0.0168365h, 0.01016195h, 0.02135145h, 0.01278978h);
    dst.write(result, gid);
}

kernel void anime4k_depth_to_space(
    texture2d<half, access::sample> srcMain [[texture(0)]],
    texture2d<half, access::read> convLast [[texture(1)]],
    texture2d<half, access::write> dst [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 dstSize = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5f) / dstSize;
    half4 base = srcMain.sample(linearSampler, uv);
    uint2 srcPos = uint2(gid.x >> 1, gid.y >> 1);
    uint subIdx = ((gid.y & 1u) << 1) | (gid.x & 1u);
    half4 residual4 = convLast.read(srcPos);
    half residual = residual4[subIdx];
    half3 rgb = clamp(base.rgb + half3(residual), half3(0.0h), half3(1.0h));
    dst.write(half4(rgb, base.a), gid);
}

"""#
}
