import CoreGraphics
import Foundation
import Metal
import Testing
@testable import GalvadosKit

struct WineUpscalingTests {
    @Test func persistsUpscalingAlgorithmWithLegacyCompatibility() throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let metadataURL = tempDir.appending(path: "Metadata.plist")
        // 模拟不含 upscalingAlgorithm 字段的旧版 Metadata.plist
        let legacy = BottleSettings()
        try legacy.encode(to: metadataURL)
        let decodedLegacy = try BottleSettings.decode(from: metadataURL)
        #expect(decodedLegacy.upscalingAlgorithm == nil)
        #expect(decodedLegacy.upscalingHud == false)

        for algorithm in UpscalingAlgorithm.allCases {
            var updated = decodedLegacy
            updated.upscalingAlgorithm = algorithm
            updated.upscalingHud = true
            try updated.encode(to: metadataURL)
            let reloaded = try BottleSettings.decode(from: metadataURL)
            #expect(reloaded.upscalingAlgorithm == algorithm)
            #expect(reloaded.upscalingHud == true)
        }
    }

    @Test func resolvesDisplayScalingModesAndRetinaRegistryFlags() {
        #expect(DisplayScalingMode.resolve(retinaMode: false, upscalingAlgorithm: nil) == .standard)
        #expect(DisplayScalingMode.resolve(retinaMode: true, upscalingAlgorithm: nil) == .nativeRetina)
        #expect(DisplayScalingMode.resolve(retinaMode: true, upscalingAlgorithm: .metalFXSpatial) == .superResolution)
        #expect(DisplayScalingMode.resolve(retinaMode: false, upscalingAlgorithm: .anime4K) == .superResolution)
        #expect(DisplayScalingMode.resolve(retinaMode: true, upscalingAlgorithm: .acnet) == .superResolution)

        #expect(DisplayScalingMode.standard.requiresRetinaRegistry == false)
        #expect(DisplayScalingMode.nativeRetina.requiresRetinaRegistry == true)
        #expect(DisplayScalingMode.superResolution.requiresRetinaRegistry == false)

        #expect(DisplayScalingMode.standard.usesUpscaling == false)
        #expect(DisplayScalingMode.nativeRetina.usesUpscaling == false)
        #expect(DisplayScalingMode.superResolution.usesUpscaling == true)
    }

    @Test func parsesRetinaModeRegistryValuesAndBlocksLiveOverlayOnRetinaSession() {
        #expect(Wine.parseRetinaModeRegistryValue("y") == true)
        #expect(Wine.parseRetinaModeRegistryValue("Y") == true)
        #expect(Wine.parseRetinaModeRegistryValue("yes") == true)
        #expect(Wine.parseRetinaModeRegistryValue("1") == true)
        #expect(Wine.parseRetinaModeRegistryValue("true") == true)
        #expect(Wine.parseRetinaModeRegistryValue(" n ") == false)
        #expect(Wine.parseRetinaModeRegistryValue("N") == false)
        #expect(Wine.parseRetinaModeRegistryValue("0") == false)
        #expect(Wine.parseRetinaModeRegistryValue("") == false)
        #expect(Wine.parseRetinaModeRegistryValue(nil) == false)

        // 原生 Retina 会话运行中禁止热叠加 1x→2x 超分覆层
        #expect(Wine.shouldAllowLiveUpscalingStart(forActiveSessionRetinaMode: true) == false)
        #expect(Wine.shouldAllowLiveUpscalingStart(forActiveSessionRetinaMode: false) == true)
        #expect(Wine.shouldAllowLiveUpscalingStart(forActiveSessionRetinaMode: nil) == true)
    }

    @Test func evaluatesOverlayVisibilityWithHiddenAuxWindowsSideBySideAndOcclusion() {
        let targetBounds = CGRect(x: 0, y: 100, width: 1280, height: 720)
        let target = OnScreenWindowSnapshot(windowID: 10, ownerPID: 500, layer: 0, alpha: 1.0, boundsCG: targetBounds)
        let overlay = OnScreenWindowSnapshot(windowID: 99, ownerPID: 100, layer: 0, alpha: 1.0, boundsCG: targetBounds)

        // 1. 目标在最前
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 10, targetContentBoundsCG: targetBounds, overlayWindowID: 99, onScreenWindows: [target]
        ) == true)

        // 2. 同进程存在 1x1 或透明辅助窗位于上方 -> 忽略，继续显示
        let tinyAux = OnScreenWindowSnapshot(windowID: 11, ownerPID: 500, layer: 0, alpha: 1.0, boundsCG: CGRect(x: 10, y: 110, width: 1, height: 1))
        let clearAux = OnScreenWindowSnapshot(windowID: 12, ownerPID: 500, layer: 0, alpha: 0.0, boundsCG: targetBounds)
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 10, targetContentBoundsCG: targetBounds, overlayWindowID: 99, onScreenWindows: [tinyAux, clearAux, target]
        ) == true)

        // 3. 覆层自身位于目标上方 -> 忽略，继续显示
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 10, targetContentBoundsCG: targetBounds, overlayWindowID: 99, onScreenWindows: [overlay, target]
        ) == true)

        // 4. Galvados 设置页与游戏左右并排不重叠 -> 继续显示，便于热切换对比
        let sideBySideSettings = OnScreenWindowSnapshot(
            windowID: 20, ownerPID: 100, layer: 0, alpha: 1.0, boundsCG: CGRect(x: 1300, y: 100, width: 600, height: 700)
        )
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 10, targetContentBoundsCG: targetBounds, overlayWindowID: 99, onScreenWindows: [sideBySideSettings, target]
        ) == true)

        // 5. 同进程弹出真实对话框覆盖内容区 -> 自动隐藏让位
        let dialog = OnScreenWindowSnapshot(
            windowID: 13, ownerPID: 500, layer: 0, alpha: 1.0, boundsCG: CGRect(x: 400, y: 300, width: 320, height: 180)
        )
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 10, targetContentBoundsCG: targetBounds, overlayWindowID: 99, onScreenWindows: [dialog, target]
        ) == false)

        // 6. 其他应用窗口覆盖内容区 -> 自动隐藏让位
        let otherApp = OnScreenWindowSnapshot(
            windowID: 30, ownerPID: 999, layer: 0, alpha: 1.0, boundsCG: CGRect(x: 200, y: 200, width: 500, height: 400)
        )
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 10, targetContentBoundsCG: targetBounds, overlayWindowID: 99, onScreenWindows: [otherApp, target]
        ) == false)

        // 7. 目标窗口不在屏幕列表（最小化 / 切换 Space） -> 隐藏
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 10, targetContentBoundsCG: targetBounds, overlayWindowID: 99, onScreenWindows: [otherApp]
        ) == false)

        // 8. 非零窗口层（如 layer=3 全屏游戏窗）不被底层 layer=0 窗口误隐藏，但会被同层前置窗口隐藏
        let fullscreenGame = OnScreenWindowSnapshot(windowID: 50, ownerPID: 500, layer: 3, alpha: 1.0, boundsCG: targetBounds)
        let sameLayerBlocker = OnScreenWindowSnapshot(windowID: 51, ownerPID: 999, layer: 3, alpha: 1.0, boundsCG: targetBounds)
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 50,
            targetContentBoundsCG: targetBounds,
            overlayWindowID: 99,
            onScreenWindows: [otherApp, fullscreenGame],
            targetWindowLayer: 3
        ) == true)
        #expect(UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: 50,
            targetContentBoundsCG: targetBounds,
            overlayWindowID: 99,
            onScreenWindows: [sameLayerBlocker, fullscreenGame],
            targetWindowLayer: 3
        ) == false)
    }

    @Test func resolvesDetachedRuntimeChildPIDsUnderDirectoryHintLibraryFolder() {
        let libraryFolder = FileManager.default.temporaryDirectory
            .appending(path: "GalvadosUpscalePIDTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        let wineDirPath = libraryFolder
            .appending(path: "Wine", directoryHint: .isDirectory)
            .standardizedFileURL.path(percentEncoded: false)
        // 显式断言 directoryHint: .isDirectory 自带尾斜杠，防止回退成手动拼 "//" 双斜杠的 bug
        #expect(wineDirPath.hasSuffix("/"))

        let wineBinaryPath = wineDirPath + "lib/wine/x86_64-unix/wine"
        let processes: [WineWindowUpscaler.ProcessSnapshot] = [
            .init(pid: 187, parentPID: 1, executablePath: "/Applications/Galvados.app/Contents/MacOS/Galvados"),
            .init(pid: 299, parentPID: 187, executablePath: wineBinaryPath),
            .init(pid: 300, parentPID: 299, executablePath: "/usr/bin/env"),
            .init(pid: 304, parentPID: 1, executablePath: wineBinaryPath),
            .init(pid: 500, parentPID: 1, executablePath: "/Applications/Safari.app/Contents/MacOS/Safari")
        ]

        let resolved = WineWindowUpscaler.resolveTargetPIDs(
            rootPID: 299,
            selfPID: 187,
            processes: processes,
            libraryFolder: libraryFolder
        )

        #expect(resolved.contains(299))
        #expect(resolved.contains(300))
        #expect(resolved.contains(304))
        #expect(!resolved.contains(187))
        #expect(!resolved.contains(500))
    }

    @Test func tracksSlidingWindowFPSAndDropsToZeroWhenIdle() {
        var counter = UpscalingFPSCounter(windowSeconds: 1.0)
        #expect(counter.currentFPS(at: 10.0) == 0)

        var lastFPS = 0
        for i in 0..<60 {
            lastFPS = counter.recordFrame(at: 10.0 + Double(i) / 60.0)
        }
        #expect(lastFPS == 60)
        #expect(counter.currentFPS(at: 11.0) == 60)
        // 半秒后旧样本淘汰一半
        #expect(counter.currentFPS(at: 11.5) == 30)
        // 超过 1 秒无新帧后归零
        #expect(counter.currentFPS(at: 12.1) == 0)

        _ = counter.recordFrame(at: 12.2)
        counter.reset()
        #expect(counter.currentFPS(at: 12.2) == 0)

        // 连续 150 帧跨越 2.5 秒，验证游标 headIndex 紧凑化后统计结果无漂移
        for i in 0..<150 {
            let t = 20.0 + Double(i) / 60.0
            _ = counter.recordFrame(at: t)
        }
        let endTime = 20.0 + 149.0 / 60.0
        let steadyFPS = counter.currentFPS(at: endTime)
        #expect(steadyFPS >= 60 && steadyFPS <= 61)
        #expect(counter.currentFPS(at: endTime + 1.5) == 0)
    }

    @Test func computesContentGeometryAndClampsBounds() {
        // 标准带标题栏窗口：CG 原点在左上 (100, 50)，屏幕高 1080
        let standard = UpscalingFrameGeometry.computeContentGeometry(
            windowBoundsCG: CGRect(x: 100, y: 50, width: 1280, height: 748),
            primaryScreenMaxY: 1080,
            backingScaleFactor: 2.0,
            capturedPixelSize: CGSize(width: 1280, height: 748),
            titleBarHeightPoints: 28
        )
        #expect(standard.overlayFrameAppKit == CGRect(x: 100, y: 282, width: 1280, height: 720))
        #expect(standard.sourceCropRegion.origin.y == 28)
        #expect(standard.sourceCropRegion.size.width == 1280)
        #expect(standard.sourceCropRegion.size.height == 720)
        #expect(standard.outputPixelSize.width == 2560)
        #expect(standard.outputPixelSize.height == 1440)

        // 无边框全屏窗口：不裁切标题栏
        let fullscreen = UpscalingFrameGeometry.computeContentGeometry(
            windowBoundsCG: CGRect(x: 0, y: 0, width: 1440, height: 900),
            primaryScreenMaxY: 900,
            backingScaleFactor: 2.0,
            capturedPixelSize: CGSize(width: 1440, height: 900),
            titleBarHeightPoints: 0
        )
        #expect(fullscreen.overlayFrameAppKit == CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(fullscreen.sourceCropRegion.origin.y == 0)
        #expect(fullscreen.sourceCropRegion.size.height == 900)
        #expect(fullscreen.outputPixelSize.width == 2880)
        #expect(fullscreen.outputPixelSize.height == 1800)

        // 标题栏高度超出窗口高度时应安全夹紧，避免零/负裁剪区域
        let clamped = UpscalingFrameGeometry.computeContentGeometry(
            windowBoundsCG: CGRect(x: 0, y: 0, width: 10, height: 10),
            primaryScreenMaxY: 900,
            backingScaleFactor: 1.0,
            capturedPixelSize: CGSize(width: 10, height: 10),
            titleBarHeightPoints: 28
        )
        #expect(clamped.sourceCropRegion.size.width >= 1)
        #expect(clamped.sourceCropRegion.size.height >= 1)
        #expect(clamped.outputPixelSize.width >= 1)
        #expect(clamped.outputPixelSize.height >= 1)
    }

    @Test func compilesAndRunsAllUpscalersOffscreenOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let common = UpscaleCommonPipelines(device: device) else {
            return
        }

        let inW = 64
        let inH = 64
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: inW, height: inH, mipmapped: false
        )
        srcDesc.usage = [.shaderRead]
        srcDesc.storageMode = .shared
        let srcTex = try #require(device.makeTexture(descriptor: srcDesc))

        // 生成含锐利黑白斜线与彩色渐变的合成测试图
        var srcPixels = [UInt8](repeating: 255, count: inW * inH * 4)
        for y in 0..<inH {
            for x in 0..<inW {
                let idx = (y * inW + x) * 4
                let isLine = abs(x - y) <= 1 || (x == 32) || (y == 32)
                if isLine {
                    srcPixels[idx] = 16
                    srcPixels[idx + 1] = 16
                    srcPixels[idx + 2] = 16
                    srcPixels[idx + 3] = 255
                } else {
                    srcPixels[idx] = UInt8(min(255, 64 + x * 2))
                    srcPixels[idx + 1] = UInt8(min(255, 80 + y * 2))
                    srcPixels[idx + 2] = UInt8(min(255, 180 + (x + y) / 2))
                    srcPixels[idx + 3] = 255
                }
            }
        }
        srcTex.replace(
            region: MTLRegionMake2D(0, 0, inW, inH),
            mipmapLevel: 0,
            withBytes: srcPixels,
            bytesPerRow: inW * 4
        )

        let upscalers: [(String, MetalUpscaler)] = [
            ("MetalFXSpatial", MetalFXSpatialUpscaler(device: device, common: common)),
            ("Anime4K", try #require(Anime4KUpscaler(device: device, common: common))),
            ("ACNet", try #require(ACNetUpscaler(device: device, common: common)))
        ]

        // 验证 2x 精确放大、非 2x（96x96）双三次适配及非零裁切（硬件 Blit 路径）
        let cases: [(MTLRegion, Int, Int)] = [
            (MTLRegionMake2D(0, 0, inW, inH), 128, 128),
            (MTLRegionMake2D(0, 0, inW, inH), 96, 96),
            (MTLRegionMake2D(0, 12, inW, inH - 12), 128, 104)
        ]
        for (cropRect, outW, outH) in cases {
            let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: outW, height: outH, mipmapped: false
            )
            dstDesc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            dstDesc.storageMode = .shared

            for (name, upscaler) in upscalers {
                let dstTex = try #require(device.makeTexture(descriptor: dstDesc))
                let cmd = try #require(queue.makeCommandBuffer())
                let encoded = upscaler.encode(
                    commandBuffer: cmd,
                    sourceTexture: srcTex,
                    sourceCropRect: cropRect,
                    destinationTexture: dstTex
                )
                #expect(encoded, "\(name) encode 失败 (\(outW)x\(outH))")
                cmd.commit()
                cmd.waitUntilCompleted()
                #expect(cmd.status == .completed, "\(name) 命令缓冲执行异常: \(String(describing: cmd.error))")

                var outPixels = [UInt8](repeating: 0, count: outW * outH * 4)
                dstTex.getBytes(
                    &outPixels,
                    bytesPerRow: outW * 4,
                    from: MTLRegionMake2D(0, 0, outW, outH),
                    mipmapLevel: 0
                )

                var minLuma = 255.0
                var maxLuma = 0.0
                var sumLuma = 0.0
                let pixelCount = outW * outH
                for i in 0..<pixelCount {
                    let idx = i * 4
                    let b = Double(outPixels[idx])
                    let g = Double(outPixels[idx + 1])
                    let r = Double(outPixels[idx + 2])
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    minLuma = min(minLuma, luma)
                    maxLuma = max(maxLuma, luma)
                    sumLuma += luma
                }
                let avgLuma = sumLuma / Double(pixelCount)
                #expect(maxLuma - minLuma > 100.0, "\(name) 输出缺少预期对比度 (\(outW)x\(outH))")
                #expect(avgLuma > 60.0 && avgLuma < 230.0, "\(name) 输出平均亮度偏离预期区间: \(avgLuma)")
            }
        }
    }
}
