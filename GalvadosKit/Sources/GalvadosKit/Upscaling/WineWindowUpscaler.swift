//
//  WineWindowUpscaler.swift
//  GalvadosKit
//

import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Metal
import QuartzCore
import ScreenCaptureKit
import os.log

/// 通过 ScreenCaptureKit + Metal 在 Wine 游戏窗口上方叠加 2x 实时超分辨率覆层
/// 全图形后端通用（D3DMetal / DXMT / DXVK / WineD3D 及 2D GDI / DirectDraw）
public final class WineWindowUpscaler: @unchecked Sendable {
    public static let shared = WineWindowUpscaler()

    private let stateLock = NSLock()
    private var hostEnabled = false
    private var sessions: [String: UpscaleSession] = [:]

    private init() {}

    /// 进程快照（供运行时目标进程识别与单元测试复用）
    struct ProcessSnapshot: Sendable {
        let pid: pid_t
        let parentPID: pid_t
        let executablePath: String?
    }

    /// 识别属于目标游戏会话的全部 PID（包含 rootPID 后代树与同 Wine 运行时下脱离父进程的独立窗口进程）
    /// 必须复用 Wine.isRuntimeProcessPath，避免 directoryHint 尾斜杠重复拼接导致匹配恒空
    static func resolveTargetPIDs(
        rootPID: pid_t,
        selfPID: pid_t,
        processes: [ProcessSnapshot],
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder
    ) -> Set<pid_t> {
        var matched = Set<pid_t>()
        if rootPID > 0 && rootPID != selfPID {
            matched.insert(rootPID)
        }

        var childrenByParent: [pid_t: [pid_t]] = [:]
        var runtimePIDs = Set<pid_t>()
        // 预计算运行时路径前缀，避免对数百个无关进程重复执行 URL 标准化与 realpath
        let prefixes = Wine.runtimePrefixes(under: libraryFolder)

        for proc in processes where proc.pid > 0 && proc.pid != selfPID {
            childrenByParent[proc.parentPID, default: []].append(proc.pid)
            if let path = proc.executablePath,
               Wine.matchesRuntimePrefixes(path, prefixes: prefixes) {
                runtimePIDs.insert(proc.pid)
            }
        }

        // BFS 扩展 rootPID 的全部后代进程
        var queue: [pid_t] = Array(matched)
        while !queue.isEmpty {
            let current = queue.removeFirst()
            for child in childrenByParent[current] ?? [] where matched.insert(child).inserted {
                queue.append(child)
            }
        }

        // 合并同运行时进程，覆盖 Wine 通过 wineserver 间接派生或 reparent 到 PID 1 的游戏窗口进程
        matched.formUnion(runtimePIDs)
        return matched
    }

    /// 仅由 GUI 主应用在启动时调用；CLI 工具不调用时不会创建任何窗口或采集会话
    public func enableHostSupport() {
        stateLock.withLock {
            hostEnabled = true
        }
    }

    /// 为指定容器启动实时超分辨率窗口追踪与渲染会话
    public func startSession(
        bottleURL: URL,
        rootPID: pid_t,
        algorithm: UpscalingAlgorithm,
        hudEnabled: Bool = false
    ) {
        let canStart = stateLock.withLock { hostEnabled }
        guard canStart else { return }
        guard MTLCreateSystemDefaultDevice() != nil else {
            Logger.wineKit.warning("Upscaling skipped: Metal device unavailable")
            return
        }

        let key = Self.bottleKey(for: bottleURL)
        let oldSession = stateLock.withLock { () -> UpscaleSession? in
            let previous = sessions.removeValue(forKey: key)
            let created = UpscaleSession(
                bottleKey: key,
                rootPID: rootPID,
                algorithm: algorithm,
                hudEnabled: hudEnabled
            )
            sessions[key] = created
            return previous
        }
        oldSession?.stop()
        if let active = stateLock.withLock({ sessions[key] }) {
            Logger.wineKit.notice("Upscaling session started: algorithm=\(algorithm.rawValue, privacy: .public), hud=\(hudEnabled), rootPID=\(rootPID)")
            active.start()
        }
    }

    /// 热切换指定容器的超分辨率算法；传 nil 表示关闭并释放覆层
    public func updateAlgorithm(
        for bottleURL: URL,
        algorithm: UpscalingAlgorithm?,
        activeRootPID: pid_t?,
        hudEnabled: Bool = false
    ) {
        let key = Self.bottleKey(for: bottleURL)
        guard let algorithm else {
            stopSession(for: bottleURL)
            return
        }
        let existing = stateLock.withLock { sessions[key] }
        if let existing {
            existing.setAlgorithm(algorithm)
            existing.setHudEnabled(hudEnabled)
            return
        }
        if let activeRootPID, activeRootPID > 0 {
            startSession(
                bottleURL: bottleURL,
                rootPID: activeRootPID,
                algorithm: algorithm,
                hudEnabled: hudEnabled
            )
        }
    }

    /// 即时开关指定容器左上角超分辨率 HUD
    public func setHudEnabled(for bottleURL: URL, enabled: Bool) {
        let key = Self.bottleKey(for: bottleURL)
        let existing = stateLock.withLock { sessions[key] }
        existing?.setHudEnabled(enabled)
    }

    /// 停止并释放指定容器的超分辨率会话
    public func stopSession(for bottleURL: URL) {
        let key = Self.bottleKey(for: bottleURL)
        let removed = stateLock.withLock { sessions.removeValue(forKey: key) }
        removed?.stop()
    }

    /// 停止并释放所有容器的超分辨率会话（用于应用退出或终止全部容器）
    public func stopAll() {
        let all = stateLock.withLock { () -> [UpscaleSession] in
            let values = Array(sessions.values)
            sessions.removeAll()
            return values
        }
        for session in all {
            session.stop()
        }
    }

    private static func bottleKey(for bottleURL: URL) -> String {
        bottleURL.standardizedFileURL.path(percentEncoded: false)
    }
}

/// 单个容器的窗口追踪、ScreenCaptureKit 采集与 Metal 覆层渲染会话
private final class UpscaleSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let bottleKey: String
    private let rootPID: pid_t
    private let captureQueue: DispatchQueue
    private let stateLock = NSLock()
    private let frameSemaphore = DispatchSemaphore(value: 1)

    // 仅在 runTrackingLoop 串行循环内读写的局部状态结构体
    private struct TrackingLoopCache {
        var cachedMetricsBounds: CGRect?
        var cachedMetricsGeneration: UInt64 = .max
        var cachedPrimaryMaxY: CGFloat = 0
        var cachedBackingScale: CGFloat = 2.0
        var cachedTitleBar: CGFloat = 0
        var lastAppliedOverlayState: AppliedOverlayState?

        mutating func reset() {
            cachedMetricsBounds = nil
            cachedMetricsGeneration = .max
            lastAppliedOverlayState = nil
        }
    }

    private struct AppliedOverlayState: Equatable, Sendable {
        let frame: CGRect
        let drawableW: Int
        let drawableH: Int
        let backingScale: CGFloat
        let shouldShow: Bool
        let targetLayer: Int
    }

    private struct HudRenderState: Equatable, Sendable {
        let enabled: Bool
        let algorithm: UpscalingAlgorithm
        let isActive: Bool
        let outputWidth: Int
        let outputHeight: Int
        let fps: Int
    }

    private var algorithm: UpscalingAlgorithm
    private var hudEnabled: Bool
    private var isStopped = false
    private var trackerTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var screenConfigGeneration: UInt64 = 0

    // HUD 状态（由 stateLock 保护）
    private var fpsCounter = UpscalingFPSCounter()
    private var lastHudUpdateTime: TimeInterval = 0
    private var renderedFrameCount: Int = 0
    private var lastOutputSize: (width: Int, height: Int) = (0, 0)

    // 渲染资源（仅在 captureQueue 内读写，避免锁争用）
    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?
    private var commonPipelines: UpscaleCommonPipelines?
    private var upscalers: [UpscalingAlgorithm: MetalUpscaler] = [:]
    private let outputPool = UpscaleTexturePool()
    private var lastSourceTexture: MTLTexture?
    private var lastCropRegion: MTLRegion?
    private var lastHotSwitchCacheTime: TimeInterval = 0
    private var hasLoggedFirstFrame = false

    // 当前采集目标与覆层状态
    private var currentWindowID: CGWindowID?
    private var currentWindowLayer: Int = 0
    private var currentStream: SCStream?
    private var currentStreamSize: (width: Int, height: Int) = (0, 0)
    private var currentGeometry: UpscalingFrameGeometry?
    private var overlayVisible = false
    private var cachedOverlayWindowID: CGWindowID?
    private var hasLoggedMissDiagnostic = false

    // 仅在 MainActor 访问
    @MainActor private var overlayWindow: NSWindow?
    @MainActor private var metalHostView: NSView?
    @MainActor private var metalLayer: CAMetalLayer?
    @MainActor private var hudContainer: NSView?
    @MainActor private var hudLabel: NSTextField?
    @MainActor private var lastHudRenderState: HudRenderState?

    init(bottleKey: String, rootPID: pid_t, algorithm: UpscalingAlgorithm, hudEnabled: Bool) {
        self.bottleKey = bottleKey
        self.rootPID = rootPID
        self.algorithm = algorithm
        self.hudEnabled = hudEnabled
        self.captureQueue = DispatchQueue(
            label: "com.galvados.upscaler.\(abs(bottleKey.hashValue))",
            qos: .userInteractive
        )
        super.init()
    }

    func setHudEnabled(_ enabled: Bool) {
        let changed = stateLock.withLock { () -> Bool in
            if hudEnabled == enabled { return false }
            hudEnabled = enabled
            lastHudUpdateTime = 0
            return true
        }
        guard changed else { return }
        scheduleHudRefresh(force: true)
    }

    func setAlgorithm(_ newAlgorithm: UpscalingAlgorithm) {
        let changed = stateLock.withLock { () -> Bool in
            if algorithm == newAlgorithm { return false }
            algorithm = newAlgorithm
            lastHudUpdateTime = 0
            return true
        }
        guard changed else { return }
        Logger.wineKit.info("Upscaling algorithm switched to \(newAlgorithm.rawValue, privacy: .public)")
        scheduleHudRefresh(force: true)
        // 静态画面下 ScreenCaptureKit 不推新帧，主动用最近一帧源纹理重绘以立即呈现切换效果
        captureQueue.async { [weak self] in
            guard let self, !self.stopped() else { return }
            let isVisible = self.stateLock.withLock { self.overlayVisible }
            guard isVisible,
                  let source = self.lastSourceTexture,
                  let crop = self.lastCropRegion else {
                return
            }
            self.renderFrameOnCaptureQueue(
                sourceTexture: source,
                cropRegion: crop,
                algorithm: newAlgorithm,
                retainedTexture: nil
            )
        }
    }

    private func currentAlgorithm() -> UpscalingAlgorithm {
        stateLock.withLock { algorithm }
    }

    private func stopped() -> Bool {
        stateLock.withLock { isStopped }
    }

    func start() {
        let observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.stateLock.withLock {
                self?.screenConfigGeneration &+= 1
            }
        }
        stateLock.withLock {
            screenObserver = observer
        }
        trackerTask = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runTrackingLoop()
        }
    }

    func stop() {
        let (shouldStop, observerToRemove, streamToStop) = stateLock.withLock {
            () -> (Bool, NSObjectProtocol?, SCStream?) in
            if isStopped { return (false, nil, nil) }
            isStopped = true
            let obs = screenObserver
            screenObserver = nil
            let s = currentStream
            currentStream = nil
            currentWindowID = nil
            return (true, obs, s)
        }
        guard shouldStop else { return }

        if let observerToRemove {
            NotificationCenter.default.removeObserver(observerToRemove)
        }
        trackerTask?.cancel()
        trackerTask = nil

        if let streamToStop {
            Task.detached(priority: .userInitiated) {
                try? await streamToStop.stopCapture()
            }
        }
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.lastSourceTexture = nil
            self.lastCropRegion = nil
            self.lastHotSwitchCacheTime = 0
            self.hasLoggedFirstFrame = false
            self.outputPool.clear()
            for upscaler in self.upscalers.values {
                upscaler.resetCaches()
            }
            self.upscalers.removeAll()
            if let cache = self.textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
            self.textureCache = nil
            self.commonPipelines = nil
            self.commandQueue = nil
            self.device = nil
        }

        Task { @MainActor [weak self] in
            self?.destroyOverlayWindow()
        }
    }

    // MARK: - 窗口追踪循环

    private func runTrackingLoop() async {
        // 等待 Wine 进程完成初始化并创建主游戏窗口
        let trackingStart = ContinuousClock.now
        var lastScanAttempt = ContinuousClock.now - .seconds(2)
        var loopCache = TrackingLoopCache()

        while !Task.isCancelled && !stopped() {
            let activeID = stateLock.withLock { currentWindowID }
            if let activeID {
                let keptAttached = await syncOverlayWithWindow(windowID: activeID, cache: &loopCache)
                if !keptAttached {
                    loopCache.reset()
                }
                try? await Task.sleep(for: .milliseconds(33))
            } else {
                loopCache.reset()
                let elapsed = lastScanAttempt.duration(to: .now)
                if elapsed >= .milliseconds(500) {
                    lastScanAttempt = .now
                    let shouldLogDiagnostic = !hasLoggedMissDiagnostic
                        && trackingStart.duration(to: .now) >= .seconds(3)
                    if let target = await findTargetGameWindow(logDiagnostic: shouldLogDiagnostic) {
                        hasLoggedMissDiagnostic = false
                        await attachToWindow(target)
                    } else if shouldLogDiagnostic {
                        hasLoggedMissDiagnostic = true
                    }
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func collectTargetPIDs() -> Set<pid_t> {
        let allPIDs = Wine.listAllProcessIDs()
        let selfPID = getpid()
        var snapshots: [WineWindowUpscaler.ProcessSnapshot] = []
        snapshots.reserveCapacity(allPIDs.count)

        for pid in allPIDs where pid > 0 && pid != selfPID {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let parentPID: pid_t = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size
                ? pid_t(info.pbi_ppid)
                : 0
            snapshots.append(WineWindowUpscaler.ProcessSnapshot(
                pid: pid,
                parentPID: parentPID,
                executablePath: Wine.processExecutablePath(pid: pid)
            ))
        }

        return WineWindowUpscaler.resolveTargetPIDs(
            rootPID: rootPID,
            selfPID: selfPID,
            processes: snapshots
        )
    }

    private func findTargetGameWindow(logDiagnostic: Bool = false) async -> SCWindow? {
        let candidatePIDs = collectTargetPIDs()
        guard !candidatePIDs.isEmpty else {
            if logDiagnostic {
                Logger.wineKit.notice("Upscaling waiting for game window: rootPID=\(self.rootPID), candidatePIDs=0")
            }
            return nil
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            ScreenCapturePermission.markVerifiedGranted()
            let allMatches = content.windows.filter { window in
                guard let app = window.owningApplication else { return false }
                guard candidatePIDs.contains(app.processID) else { return false }
                return window.frame.width >= 200 && window.frame.height >= 150
            }
            // 优先匹配标准窗口层（layer == 0），若游戏独占/无边框窗口位于更高层再回退到高层窗口
            let standardMatches = allMatches.filter { $0.windowLayer == 0 }
            let chosen = standardMatches.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
                ?? allMatches.filter { $0.windowLayer > 0 }
                    .max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) })
            if chosen == nil && logDiagnostic {
                let candidateSummary = content.windows
                    .filter { window in
                        guard let pid = window.owningApplication?.processID else { return false }
                        return candidatePIDs.contains(pid)
                    }
                    .prefix(8)
                    .map { win in
                        let pid = win.owningApplication?.processID ?? 0
                        return "id=\(win.windowID)/pid=\(pid)/layer=\(win.windowLayer)/\(Int(win.frame.width))x\(Int(win.frame.height))"
                    }
                    .joined(separator: ", ")
                Logger.wineKit.notice("Upscaling still searching window: rootPID=\(self.rootPID), candidatePIDs=\(candidatePIDs.count), totalSCWindows=\(content.windows.count), matchedAnySize=[\(candidateSummary, privacy: .public)]")
            }
            return chosen
        } catch {
            let nsError = error as NSError
            if nsError.domain == SCStreamErrorDomain || !ScreenCapturePermission.isGranted {
                Logger.wineKit.notice("Upscaling stopped: Screen Recording access unavailable (\(error.localizedDescription))")
                stop()
                return nil
            }
            Logger.wineKit.debug("Failed to query SCShareableContent: \(error.localizedDescription)")
            return nil
        }
    }

    private func attachToWindow(_ window: SCWindow) async {
        guard !stopped() else { return }

        let windowFrame = window.frame
        let targetWindowID = window.windowID
        let targetWindowLayer = Int(window.windowLayer)
        let (primaryMaxY, backingScale, titleBar) = await MainActor.run {
            let maxY = Self.primaryScreenMaxY()
            return (
                maxY,
                Self.backingScaleFactor(forCGRect: windowFrame, primaryMaxY: maxY),
                Self.estimatedTitleBarHeight(forCGRect: windowFrame, primaryMaxY: maxY)
            )
        }
        let capW = max(1, Int(windowFrame.width.rounded()))
        let capH = max(1, Int(windowFrame.height.rounded()))

        let geometry = UpscalingFrameGeometry.computeContentGeometry(
            windowBoundsCG: windowFrame,
            primaryScreenMaxY: primaryMaxY,
            backingScaleFactor: backingScale,
            capturedPixelSize: CGSize(width: capW, height: capH),
            titleBarHeightPoints: titleBar
        )

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = capW
        config.height = capH
        config.scalesToFit = false
        config.captureResolution = .nominal
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3

        await MainActor.run {
            ensureOverlayWindow(frame: geometry.overlayFrameAppKit, drawableSize: geometry.outputPixelSize, backingScale: backingScale)
        }

        stateLock.withLock {
            currentWindowID = targetWindowID
            currentWindowLayer = targetWindowLayer
            currentStreamSize = (capW, capH)
            currentGeometry = geometry
            overlayVisible = true
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            try await stream.startCapture()
        } catch {
            stateLock.withLock {
                currentWindowID = nil
                currentWindowLayer = 0
                overlayVisible = false
            }
            Logger.wineKit.error("Failed to start SCStream capture: \(error.localizedDescription)")
            return
        }

        if stopped() {
            try? await stream.stopCapture()
            return
        }

        stateLock.withLock {
            currentStream = stream
        }

        Logger.wineKit.notice("Upscaling attached: windowID=\(targetWindowID), layer=\(targetWindowLayer), capture=\(capW)x\(capH), output=\(geometry.outputPixelSize.width)x\(geometry.outputPixelSize.height), algorithm=\(self.currentAlgorithm().rawValue, privacy: .public)")

        await MainActor.run {
            updateOverlayVisibilityAndOrder(shouldShow: true, targetWindowLayer: targetWindowLayer)
        }
    }

    /// 同步覆层与目标游戏窗口几何/遮挡状态；返回 false 表示目标已消失并已卸载采集流
    private func syncOverlayWithWindow(windowID: CGWindowID, cache: inout TrackingLoopCache) async -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            return true
        }

        // 单次遍历并提前截断：仅收集排在目标窗口之前及目标自身快照，跳过后方无关窗口
        var prefixSnapshots: [OnScreenWindowSnapshot] = []
        var targetBounds: CGRect?
        var targetLayer = 0
        for info in list {
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict) else {
                continue
            }
            let pid = info[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            prefixSnapshots.append(OnScreenWindowSnapshot(
                windowID: id,
                ownerPID: pid,
                layer: layer,
                alpha: alpha,
                boundsCG: rect
            ))
            if id == windowID {
                targetBounds = rect
                targetLayer = layer
                break
            }
        }

        guard let bounds = targetBounds else {
            // 目标窗口已关闭或最小化，卸载当前采集流并重新等待窗口出现
            await detachCurrentStream()
            return false
        }

        let currentGen = stateLock.withLock { screenConfigGeneration }
        let primaryMaxY: CGFloat
        let backingScale: CGFloat
        let titleBar: CGFloat
        if cache.cachedMetricsBounds == bounds && cache.cachedMetricsGeneration == currentGen {
            primaryMaxY = cache.cachedPrimaryMaxY
            backingScale = cache.cachedBackingScale
            titleBar = cache.cachedTitleBar
        } else {
            let metrics = await MainActor.run {
                let maxY = Self.primaryScreenMaxY()
                return (
                    maxY,
                    Self.backingScaleFactor(forCGRect: bounds, primaryMaxY: maxY),
                    Self.estimatedTitleBarHeight(forCGRect: bounds, primaryMaxY: maxY)
                )
            }
            primaryMaxY = metrics.0
            backingScale = metrics.1
            titleBar = metrics.2
            cache.cachedMetricsBounds = bounds
            cache.cachedMetricsGeneration = currentGen
            cache.cachedPrimaryMaxY = primaryMaxY
            cache.cachedBackingScale = backingScale
            cache.cachedTitleBar = titleBar
        }

        let clampedTitleBar = max(0, min(titleBar, max(0, bounds.height - 1)))
        let contentCG = CGRect(
            x: bounds.origin.x,
            y: bounds.origin.y + clampedTitleBar,
            width: max(1, bounds.width),
            height: max(1, bounds.height - clampedTitleBar)
        )
        let overlayID = stateLock.withLock { cachedOverlayWindowID }
        let shouldShow = UpscalingOverlayVisibility.shouldShowOverlay(
            targetWindowID: windowID,
            targetContentBoundsCG: contentCG,
            overlayWindowID: overlayID,
            onScreenWindows: prefixSnapshots,
            targetWindowLayer: targetLayer
        )

        let newCapW = max(1, Int(bounds.width.rounded()))
        let newCapH = max(1, Int(bounds.height.rounded()))
        let (stream, oldSize) = stateLock.withLock { (currentStream, currentStreamSize) }
        if let stream, (newCapW != oldSize.width || newCapH != oldSize.height) {
            let updatedConfig = SCStreamConfiguration()
            updatedConfig.width = newCapW
            updatedConfig.height = newCapH
            updatedConfig.scalesToFit = false
            updatedConfig.captureResolution = .nominal
            updatedConfig.showsCursor = false
            updatedConfig.pixelFormat = kCVPixelFormatType_32BGRA
            updatedConfig.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            updatedConfig.queueDepth = 3
            try? await stream.updateConfiguration(updatedConfig)
            stateLock.withLock {
                currentStreamSize = (newCapW, newCapH)
            }
        }

        let geometry = UpscalingFrameGeometry.computeContentGeometry(
            windowBoundsCG: bounds,
            primaryScreenMaxY: primaryMaxY,
            backingScaleFactor: backingScale,
            capturedPixelSize: CGSize(width: newCapW, height: newCapH),
            titleBarHeightPoints: titleBar
        )
        stateLock.withLock {
            currentWindowLayer = targetLayer
            currentGeometry = geometry
            overlayVisible = shouldShow
        }

        // 仅当位置、分辨率、可见性或层级发生变化时才切换至 MainActor 更新窗口
        let nextState = AppliedOverlayState(
            frame: geometry.overlayFrameAppKit,
            drawableW: geometry.outputPixelSize.width,
            drawableH: geometry.outputPixelSize.height,
            backingScale: backingScale,
            shouldShow: shouldShow,
            targetLayer: targetLayer
        )
        if nextState != cache.lastAppliedOverlayState {
            cache.lastAppliedOverlayState = nextState
            await MainActor.run {
                updateOverlayFrameIfNeeded(
                    frame: nextState.frame,
                    drawableSize: (nextState.drawableW, nextState.drawableH),
                    backingScale: nextState.backingScale
                )
                updateOverlayVisibilityAndOrder(shouldShow: nextState.shouldShow, targetWindowLayer: nextState.targetLayer)
            }
        }
        // 周期性刷新 FPS，确保游戏画面静止超 1 秒时能自然回落至 0 FPS
        scheduleHudRefresh(force: false)
        return true
    }

    private func detachCurrentStream() async {
        let stream = stateLock.withLock { () -> SCStream? in
            let s = currentStream
            currentStream = nil
            currentWindowID = nil
            currentWindowLayer = 0
            overlayVisible = false
            fpsCounter.reset()
            renderedFrameCount = 0
            lastOutputSize = (0, 0)
            lastHudUpdateTime = 0
            return s
        }
        if let stream {
            try? await stream.stopCapture()
        }
        captureQueue.async { [weak self] in
            self?.lastSourceTexture = nil
            self?.lastCropRegion = nil
            self?.lastHotSwitchCacheTime = 0
            self?.hasLoggedFirstFrame = false
        }
        await MainActor.run {
            overlayWindow?.orderOut(nil)
        }
    }

    // MARK: - ScreenCaptureKit 回调与 Metal 渲染

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Logger.wineKit.info("SCStream stopped with error: \(error.localizedDescription)")
        Task.detached(priority: .utility) { [weak self] in
            await self?.detachCurrentStream()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped() else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let (geometry, isVisible, selectedAlgorithm) = stateLock.withLock {
            (currentGeometry, overlayVisible, algorithm)
        }
        guard isVisible, let geometry else { return }
        guard ensureMetalResources(), let textureCache else { return }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0 else { return }

        var cvTexture: CVMetalTexture?
        let statusCode = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            .bgra8Unorm,
            srcW,
            srcH,
            0,
            &cvTexture
        )
        guard statusCode == kCVReturnSuccess,
              let cvTexture,
              let sourceTexture = CVMetalTextureGetTexture(cvTexture) else {
            return
        }

        let crop = clampedCropRegion(geometry.sourceCropRegion, textureWidth: srcW, textureHeight: srcH)
        let retainedTexture = SendableTextureBox(value: cvTexture)
        renderFrameOnCaptureQueue(
            sourceTexture: sourceTexture,
            cropRegion: crop,
            algorithm: selectedAlgorithm,
            retainedTexture: retainedTexture,
            cacheForHotSwitch: true
        )
    }

    private func renderFrameOnCaptureQueue(
        sourceTexture: MTLTexture,
        cropRegion: MTLRegion,
        algorithm selectedAlgorithm: UpscalingAlgorithm,
        retainedTexture: SendableTextureBox?,
        cacheForHotSwitch: Bool = false
    ) {
        // 非阻塞背压：GPU 仍在处理上一帧时丢弃本帧，防止管线堆积
        guard frameSemaphore.wait(timeout: .now()) == .success else { return }
        var didCommit = false
        defer {
            if !didCommit {
                frameSemaphore.signal()
            }
        }

        guard let commandQueue,
              let device,
              let layer = fetchMetalLayerOnQueue(),
              let upscaler = obtainUpscaler(for: selectedAlgorithm),
              let drawable = layer.nextDrawable() else {
            return
        }
        let dstTex = drawable.texture
        let outW = dstTex.width
        let outH = dstTex.height
        guard outW > 0, outH > 0 else { return }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }

        // 合并输入裁切与热切缓存：带标题栏窗口仅执行一次硬件 Blit，全屏场景按 4Hz 节流缓存
        let isFullSource = cropRegion.origin.x == 0
            && cropRegion.origin.y == 0
            && cropRegion.size.width == sourceTexture.width
            && cropRegion.size.height == sourceTexture.height
        let effectiveSource: MTLTexture
        let effectiveCrop: MTLRegion
        let now = CACurrentMediaTime()

        if !isFullSource {
            guard let croppedCopy = outputPool.texture(
                slot: "cropped_source",
                device: device,
                width: cropRegion.size.width,
                height: cropRegion.size.height,
                pixelFormat: sourceTexture.pixelFormat,
                usage: [.shaderRead]
            ),
            let cropBlit = commandBuffer.makeBlitCommandEncoder() else {
                return
            }
            cropBlit.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: cropRegion.origin,
                sourceSize: cropRegion.size,
                to: croppedCopy,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            cropBlit.endEncoding()
            effectiveSource = croppedCopy
            effectiveCrop = MTLRegionMake2D(0, 0, cropRegion.size.width, cropRegion.size.height)
            if cacheForHotSwitch {
                lastSourceTexture = croppedCopy
                lastCropRegion = effectiveCrop
                lastHotSwitchCacheTime = now
            }
        } else {
            effectiveSource = sourceTexture
            effectiveCrop = cropRegion
            let needsHotSwitchCopy = cacheForHotSwitch && (
                lastSourceTexture == nil
                    || lastSourceTexture?.width != sourceTexture.width
                    || lastSourceTexture?.height != sourceTexture.height
                    || now - lastHotSwitchCacheTime >= 0.25
            )
            if needsHotSwitchCopy,
               let cachedCopy = outputPool.texture(
                slot: "last_source",
                device: device,
                width: sourceTexture.width,
                height: sourceTexture.height,
                pixelFormat: sourceTexture.pixelFormat,
                usage: [.shaderRead]
               ),
               let copyBlit = commandBuffer.makeBlitCommandEncoder() {
                copyBlit.copy(
                    from: sourceTexture,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: sourceTexture.width, height: sourceTexture.height, depth: 1),
                    to: cachedCopy,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                copyBlit.endEncoding()
                lastSourceTexture = cachedCopy
                lastCropRegion = cropRegion
                lastHotSwitchCacheTime = now
            }
        }

        // CAMetalLayer 已设 framebufferOnly=false，支持 .shaderWrite 时直写 drawable 避免额外 2x Blit
        let canWriteDirectly = dstTex.usage.contains(.shaderWrite)
        let renderTarget: MTLTexture
        if canWriteDirectly {
            renderTarget = dstTex
        } else {
            guard let workOut = outputPool.texture(
                slot: "overlay_out",
                device: device,
                width: outW,
                height: outH,
                pixelFormat: .bgra8Unorm,
                usage: [.shaderRead, .shaderWrite, .renderTarget]
            ) else {
                return
            }
            renderTarget = workOut
        }

        guard upscaler.encode(
            commandBuffer: commandBuffer,
            sourceTexture: effectiveSource,
            sourceCropRect: effectiveCrop,
            destinationTexture: renderTarget
        ) else {
            return
        }

        if !canWriteDirectly {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { return }
            blit.copy(
                from: renderTarget,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: outW, height: outH, depth: 1),
                to: dstTex,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
        }

        commandBuffer.present(drawable)
        commandBuffer.addCompletedHandler { [weak self] _ in
            // 持有 CVMetalTexture 至 GPU 完成读取，随后释放背压信号量
            _ = retainedTexture
            self?.frameSemaphore.signal()
            if let cache = self?.textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
        didCommit = true
        commandBuffer.commit()
        let isFirstFrame = !hasLoggedFirstFrame
        if isFirstFrame {
            hasLoggedFirstFrame = true
            Logger.wineKit.notice("Upscaling first frame rendered: crop=\(cropRegion.size.width)x\(cropRegion.size.height), output=\(outW)x\(outH), algorithm=\(selectedAlgorithm.rawValue, privacy: .public)")
        }
        let shouldPushHud = stateLock.withLock { () -> Bool in
            lastOutputSize = (outW, outH)
            if cacheForHotSwitch {
                _ = fpsCounter.recordFrame(at: now)
                renderedFrameCount += 1
            }
            if isFirstFrame || !cacheForHotSwitch {
                lastHudUpdateTime = now
                return hudEnabled
            }
            guard hudEnabled, now - lastHudUpdateTime >= 0.25 else {
                return false
            }
            lastHudUpdateTime = now
            return true
        }
        if shouldPushHud {
            pushHudSnapshotToMainActor()
        }
    }

    private func scheduleHudRefresh(force: Bool) {
        let now = CACurrentMediaTime()
        let shouldUpdate = stateLock.withLock { () -> Bool in
            if force {
                lastHudUpdateTime = now
                return true
            }
            guard hudEnabled, now - lastHudUpdateTime >= 0.25 else {
                return false
            }
            lastHudUpdateTime = now
            return true
        }
        guard shouldUpdate else { return }
        pushHudSnapshotToMainActor()
    }

    private func pushHudSnapshotToMainActor() {
        let now = CACurrentMediaTime()
        let snapshot = stateLock.withLock { () -> (Bool, UpscalingAlgorithm, Bool, (Int, Int), Int) in
            let fps = fpsCounter.currentFPS(at: now)
            return (hudEnabled, algorithm, renderedFrameCount > 0, lastOutputSize, fps)
        }
        Task { @MainActor [weak self] in
            self?.updateHudContent(
                enabled: snapshot.0,
                algorithm: snapshot.1,
                isActive: snapshot.2,
                outputSize: snapshot.3,
                fps: snapshot.4
            )
        }
    }

    private func clampedCropRegion(_ region: MTLRegion, textureWidth: Int, textureHeight: Int) -> MTLRegion {
        let originX = max(0, min(textureWidth - 1, region.origin.x))
        let originY = max(0, min(textureHeight - 1, region.origin.y))
        let sizeW = max(1, min(textureWidth - originX, region.size.width))
        let sizeH = max(1, min(textureHeight - originY, region.size.height))
        return MTLRegionMake2D(originX, originY, sizeW, sizeH)
    }

    private func ensureMetalResources() -> Bool {
        if device != nil && commandQueue != nil && textureCache != nil && commonPipelines != nil {
            return true
        }
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue(),
              let common = UpscaleCommonPipelines(device: dev) else {
            return false
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache) == kCVReturnSuccess,
              let cache else {
            return false
        }
        self.device = dev
        self.commandQueue = queue
        self.textureCache = cache
        self.commonPipelines = common
        return true
    }

    private func obtainUpscaler(for algorithm: UpscalingAlgorithm) -> MetalUpscaler? {
        if let existing = upscalers[algorithm] {
            return existing
        }
        guard let device, let commonPipelines else { return nil }
        let created: MetalUpscaler?
        switch algorithm {
        case .metalFXSpatial:
            created = MetalFXSpatialUpscaler(device: device, common: commonPipelines)
        case .anime4K:
            created = Anime4KUpscaler(device: device, common: commonPipelines)
        case .acnet:
            created = ACNetUpscaler(device: device, common: commonPipelines)
        }
        if let created {
            upscalers[algorithm] = created
        }
        return created
    }

    private func fetchMetalLayerOnQueue() -> CAMetalLayer? {
        stateLock.withLock { cachedMetalLayer }
    }

    private var cachedMetalLayer: CAMetalLayer?

    // MARK: - 覆层窗口管理（MainActor）

    @MainActor
    private func ensureOverlayWindow(frame: CGRect, drawableSize: (width: Int, height: Int), backingScale: CGFloat) {
        if overlayWindow != nil, metalLayer != nil {
            updateOverlayFrameIfNeeded(frame: frame, drawableSize: drawableSize, backingScale: backingScale)
            return
        }

        let window = NSWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        // 使用 floating 层级，防止前台 Wine 游戏窗口反压后台 Galvados 拥有的超分覆层
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let rootView = NSView(frame: CGRect(origin: .zero, size: frame.size))
        rootView.wantsLayer = true
        rootView.autoresizingMask = [.width, .height]

        // 底层独立 layer-hosting 宿主视图承载 CAMetalLayer：先赋 layer 再设 wantsLayer，避免 AppKit 替换自定义层
        let metalHostView = NSView(frame: rootView.bounds)
        metalHostView.autoresizingMask = [.width, .height]
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.isOpaque = true
        layer.contentsScale = max(1.0, backingScale)
        layer.drawableSize = CGSize(width: drawableSize.width, height: drawableSize.height)
        layer.frame = metalHostView.bounds
        layer.zPosition = 0
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        metalHostView.layer = layer
        metalHostView.wantsLayer = true
        rootView.addSubview(metalHostView)

        // 左上角半透明胶囊 HUD（显示超分生效状态、算法名称、输出分辨率与实时 FPS）
        let hudView = NSView(frame: .zero)
        hudView.wantsLayer = true
        hudView.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.74).cgColor
        hudView.layer?.cornerRadius = 6
        hudView.layer?.borderWidth = 0.5
        hudView.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.2).cgColor
        hudView.layer?.zPosition = 100
        hudView.isHidden = true

        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        label.textColor = .white
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.lineBreakMode = .byClipping
        hudView.addSubview(label)
        rootView.addSubview(hudView)

        window.contentView = rootView

        self.overlayWindow = window
        self.metalHostView = metalHostView
        self.metalLayer = layer
        self.hudContainer = hudView
        self.hudLabel = label
        let winNum = window.windowNumber
        stateLock.withLock {
            self.cachedMetalLayer = layer
            if winNum > 0 {
                self.cachedOverlayWindowID = CGWindowID(winNum)
            }
        }
        pushHudSnapshotToMainActor()
    }

    @MainActor
    private func updateOverlayFrameIfNeeded(frame: CGRect, drawableSize: (width: Int, height: Int), backingScale: CGFloat) {
        guard let window = overlayWindow, let layer = metalLayer else { return }
        if window.frame != frame {
            window.setFrame(frame, display: false)
            let localBounds = CGRect(origin: .zero, size: frame.size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalHostView?.frame = localBounds
            layer.frame = localBounds
            CATransaction.commit()
            layoutHudBadge()
        }
        let targetScale = max(1.0, backingScale)
        if layer.contentsScale != targetScale {
            layer.contentsScale = targetScale
        }
        let targetSize = CGSize(width: drawableSize.width, height: drawableSize.height)
        if layer.drawableSize != targetSize {
            layer.drawableSize = targetSize
        }
    }

    @MainActor
    private func updateHudContent(
        enabled: Bool,
        algorithm: UpscalingAlgorithm,
        isActive: Bool,
        outputSize: (Int, Int),
        fps: Int
    ) {
        guard let hudView = hudContainer, let label = hudLabel else { return }
        let nextState = HudRenderState(
            enabled: enabled,
            algorithm: algorithm,
            isActive: isActive,
            outputWidth: outputSize.0,
            outputHeight: outputSize.1,
            fps: fps
        )
        // HUD 内容未变时跳过 AttributedString 构造、图层属性重设与布局计算
        guard nextState != lastHudRenderState else { return }
        lastHudRenderState = nextState
        hudView.isHidden = !enabled
        guard enabled else { return }

        let dotColor = isActive ? NSColor.systemGreen : NSColor.systemOrange
        let text = NSMutableAttributedString(
            string: "● ",
            attributes: [
                .foregroundColor: dotColor,
                .font: NSFont.systemFont(ofSize: 10, weight: .bold)
            ]
        )
        let statusText: String
        if isActive && outputSize.0 > 0 && outputSize.1 > 0 {
            statusText = "\(algorithm.hudBadgeName) · \(outputSize.0)×\(outputSize.1) · \(fps) FPS"
        } else {
            statusText = "\(algorithm.hudBadgeName) · \(fps) FPS"
        }
        text.append(NSAttributedString(
            string: statusText,
            attributes: [
                .foregroundColor: NSColor.white,
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            ]
        ))
        label.attributedStringValue = text
        label.sizeToFit()
        layoutHudBadge()
    }

    @MainActor
    private func layoutHudBadge() {
        guard let contentView = overlayWindow?.contentView,
              let hudView = hudContainer,
              let label = hudLabel else {
            return
        }
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let margin: CGFloat = 10
        let labelSize = label.fittingSize
        let badgeWidth = ceil(labelSize.width) + padX * 2
        let badgeHeight = ceil(labelSize.height) + padY * 2
        label.frame = CGRect(x: padX, y: padY, width: ceil(labelSize.width), height: ceil(labelSize.height))
        hudView.frame = CGRect(
            x: margin,
            y: max(margin, contentView.bounds.height - badgeHeight - margin),
            width: badgeWidth,
            height: badgeHeight
        )
    }

    @MainActor
    private func updateOverlayVisibilityAndOrder(shouldShow: Bool, targetWindowLayer: Int = 0) {
        guard let window = overlayWindow else { return }
        if shouldShow {
            let desiredLevel = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, targetWindowLayer + 1))
            if window.level != desiredLevel {
                window.level = desiredLevel
            }
            if !window.isVisible {
                window.orderFrontRegardless()
            }
            let winNum = window.windowNumber
            if winNum > 0 {
                let targetID = CGWindowID(winNum)
                stateLock.withLock {
                    if self.cachedOverlayWindowID != targetID {
                        self.cachedOverlayWindowID = targetID
                    }
                }
            }
        } else if window.isVisible {
            window.orderOut(nil)
        }
    }

    @MainActor
    private func destroyOverlayWindow() {
        stateLock.withLock {
            cachedMetalLayer = nil
            cachedOverlayWindowID = nil
        }
        lastHudRenderState = nil
        hudLabel = nil
        hudContainer = nil
        metalLayer = nil
        metalHostView = nil
        overlayWindow?.orderOut(nil)
        overlayWindow?.close()
        overlayWindow = nil
    }

    // MARK: - 屏幕与坐标辅助

    @MainActor
    private static func primaryScreenMaxY() -> CGFloat {
        // CG 全局坐标系原点位于主显示器（screens[0]）左上角
        NSScreen.screens.first?.frame.maxY ?? 0
    }

    @MainActor
    private static func targetScreen(forCGRect cgRect: CGRect, primaryMaxY: CGFloat) -> NSScreen? {
        let appKitRect = UpscalingFrameGeometry.appKitFrame(fromCGWindowBounds: cgRect, primaryScreenMaxY: primaryMaxY)
        let center = CGPoint(x: appKitRect.midX, y: appKitRect.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    @MainActor
    private static func backingScaleFactor(forCGRect cgRect: CGRect, primaryMaxY: CGFloat) -> CGFloat {
        targetScreen(forCGRect: cgRect, primaryMaxY: primaryMaxY)?.backingScaleFactor ?? 2.0
    }

    @MainActor
    private static func estimatedTitleBarHeight(forCGRect cgRect: CGRect, primaryMaxY: CGFloat) -> CGFloat {
        guard let screen = targetScreen(forCGRect: cgRect, primaryMaxY: primaryMaxY) else {
            return 28
        }
        let appKitRect = UpscalingFrameGeometry.appKitFrame(fromCGWindowBounds: cgRect, primaryScreenMaxY: primaryMaxY)
        // 无边框全屏（覆盖整块屏幕）不裁切标题栏
        let coversScreen = abs(appKitRect.width - screen.frame.width) <= 2
            && abs(appKitRect.height - screen.frame.height) <= 2
        return coversScreen ? 0 : 28
    }
}

/// 仅用于在 Metal 命令缓冲完成回调中延长 CVMetalTexture 生命周期的 Sendable 包装
private struct SendableTextureBox: @unchecked Sendable {
    let value: CVMetalTexture
}
