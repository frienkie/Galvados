//
//  UpscalingTypes.swift
//  GalvadosKit
//

import AppKit
import CoreGraphics
import Darwin
import Metal
import os

public extension Notification.Name {
    static let screenCapturePermissionDidUpdate = Notification.Name("com.galvados.screenCapturePermissionDidUpdate")
}

/// 实时超分辨率算法枚举（持久化于容器 Metadata.plist）
public enum UpscalingAlgorithm: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case metalFXSpatial
    case anime4K
    case acnet

    /// HUD 胶囊中展示的紧凑算法名称
    public var hudBadgeName: String {
        switch self {
        case .metalFXSpatial: return "MetalFX"
        case .anime4K: return "Anime4K"
        case .acnet: return "ACNet"
        }
    }
}

/// 基于滑动时间窗口的超分辨率帧率统计器（使用游标避免每帧数组左移）
struct UpscalingFPSCounter: Sendable {
    private let windowSeconds: TimeInterval
    private var timestamps: [TimeInterval] = []
    private var headIndex: Int = 0

    init(windowSeconds: TimeInterval = 1.0) {
        self.windowSeconds = max(0.25, windowSeconds)
    }

    mutating func recordFrame(at timestamp: TimeInterval) -> Int {
        timestamps.append(timestamp)
        return pruneAndCalculate(at: timestamp)
    }

    mutating func currentFPS(at timestamp: TimeInterval) -> Int {
        pruneAndCalculate(at: timestamp)
    }

    mutating func reset() {
        timestamps.removeAll(keepingCapacity: true)
        headIndex = 0
    }

    private mutating func pruneAndCalculate(at timestamp: TimeInterval) -> Int {
        let cutoff = timestamp - windowSeconds
        while headIndex < timestamps.count && timestamps[headIndex] < cutoff {
            headIndex += 1
        }
        let activeCount = timestamps.count - headIndex
        if activeCount == 0 {
            timestamps.removeAll(keepingCapacity: true)
            headIndex = 0
        } else if headIndex >= 64 && headIndex * 2 >= timestamps.count {
            timestamps.removeFirst(headIndex)
            headIndex = 0
        }
        return Int((Double(activeCount) / windowSeconds).rounded())
    }
}

/// 容器设置中的显示模式（标准 1x / 原生 Retina 2x / 超分辨率 1x → 2x）
public enum DisplayScalingMode: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case standard
    case nativeRetina
    case superResolution

    public var id: String { rawValue }

    /// 是否需要在 Wine 注册表中开启原生 RetinaMode（超分模式下保持游戏 1x 渲染）
    public var requiresRetinaRegistry: Bool {
        self == .nativeRetina
    }

    /// 是否启用了主机侧实时超分辨率覆层
    public var usesUpscaling: Bool {
        self == .superResolution
    }

    /// 根据注册表 RetinaMode 与持久化超分算法解析当前显示模式
    public static func resolve(
        retinaMode: Bool,
        upscalingAlgorithm: UpscalingAlgorithm?
    ) -> DisplayScalingMode {
        if upscalingAlgorithm != nil {
            return .superResolution
        }
        return retinaMode ? .nativeRetina : .standard
    }
}

/// macOS 屏幕录制权限静默检测与引导入口
/// 严禁在设置界面自动调用 SCShareableContent，避免触发重复的系统录屏授权弹窗
public enum ScreenCapturePermission: Sendable {
    private static let verifiedGranted = OSAllocatedUnfairLock(initialState: false)
    private static let requestedInCurrentProcess = OSAllocatedUnfairLock(initialState: false)

    /// 当前进程生命周期内是否已触发过一次系统原生录屏权限请求
    public static var hasRequestedInCurrentProcess: Bool {
        requestedInCurrentProcess.withLock { $0 }
    }

    /// 100% 静默检测：绝不触发系统弹窗
    public static var isGranted: Bool {
        if CGPreflightScreenCaptureAccess() {
            verifiedGranted.withLock { $0 = true }
            return true
        }
        return verifiedGranted.withLock { $0 }
    }

    static func markVerifiedGranted() {
        let didTransition = verifiedGranted.withLock { state -> Bool in
            if state { return false }
            state = true
            return true
        }
        if didTransition {
            Task { @MainActor in
                NotificationCenter.default.post(name: .screenCapturePermissionDidUpdate, object: nil)
            }
        }
    }

    /// 触发 macOS 原生屏幕录制授权弹窗，并自动在系统隐私列表中注册应用开关
    /// 由用户在系统弹窗中决定是否跳转至系统设置，不在代码侧同步强制拉起设置页
    @discardableResult
    public static func request() -> Bool {
        requestedInCurrentProcess.withLock { $0 = true }
        let granted = CGRequestScreenCaptureAccess()
        if granted {
            markVerifiedGranted()
        }
        return granted
    }

    /// 采集请求权限前当前在屏的外部窗口 ID 基线快照，供差分兜底识别系统授权弹窗
    public static func visibleExternalWindowIDs() -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        let selfPID = getpid()
        var ids = Set<CGWindowID>()
        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID != selfPID,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha > 0.01 && bounds.width >= 200 && bounds.height >= 100 {
                ids.insert(windowID)
            }
        }
        return ids
    }

    /// 检测屏幕上是否已出现 macOS 系统授权弹窗（大小写不敏感进程名匹配 + 请求前后高层浮窗差分双保险）
    public static func hasVisibleSystemPrompt(excludingWindowIDs beforeIDs: Set<CGWindowID> = []) -> Bool {
        visibleSystemPromptPID(excludingWindowIDs: beforeIDs) != nil
    }

    /// 若屏幕上已有未关闭的系统授权弹窗，直接将其激活提到前台，避免向 tccd 串行队列重复堆叠弹窗
    @MainActor
    public static func activateVisibleSystemPromptIfPresent() -> Bool {
        guard let pid = visibleSystemPromptPID() else { return false }
        NSRunningApplication(processIdentifier: pid)?.activate()
        return true
    }

    private static func visibleSystemPromptPID(excludingWindowIDs beforeIDs: Set<CGWindowID> = []) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        let selfPID = getpid()
        // macOS 实际进程名为 universalAccessAuthWarn（首字母小写），统一转小写比较
        let promptOwners: Set<String> = [
            "universalaccessauthwarn",
            "coreservicesuiagent",
            "usernotificationcenter",
            "securityagent"
        ]
        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID != selfPID,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01 && bounds.width >= 200 && bounds.height >= 100 else {
                continue
            }
            if let owner = info[kCGWindowOwnerName as String] as? String,
               promptOwners.contains(owner.lowercased()) {
                return ownerPID
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if !beforeIDs.isEmpty && !beforeIDs.contains(windowID) && layer > 0 {
                return ownerPID
            }
        }
        return nil
    }

    /// 跳转到系统设置中的「屏幕录制与系统音频录制」页面
    @MainActor
    public static func openSystemSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

/// 所有 Metal 超分辨率算法的统一编码接口
protocol MetalUpscaler {
    func encode(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        sourceCropRect: MTLRegion,
        destinationTexture: MTLTexture
    ) -> Bool

    func resetCaches()
}

/// 窗口捕获裁切与覆层窗口几何计算结果
struct UpscalingFrameGeometry: Equatable, Sendable {
    let overlayFrameAppKit: CGRect
    let sourceCropRegion: MTLRegion
    let outputPixelSize: (width: Int, height: Int)

    static func == (lhs: UpscalingFrameGeometry, rhs: UpscalingFrameGeometry) -> Bool {
        lhs.overlayFrameAppKit == rhs.overlayFrameAppKit
            && lhs.sourceCropRegion.origin.x == rhs.sourceCropRegion.origin.x
            && lhs.sourceCropRegion.origin.y == rhs.sourceCropRegion.origin.y
            && lhs.sourceCropRegion.size.width == rhs.sourceCropRegion.size.width
            && lhs.sourceCropRegion.size.height == rhs.sourceCropRegion.size.height
            && lhs.outputPixelSize.width == rhs.outputPixelSize.width
            && lhs.outputPixelSize.height == rhs.outputPixelSize.height
    }

    /// 将 CoreGraphics 全局窗口坐标（左上原点）转换为 AppKit 屏幕坐标（左下原点）
    static func appKitFrame(fromCGWindowBounds cgBounds: CGRect, primaryScreenMaxY: CGFloat) -> CGRect {
        CGRect(
            x: cgBounds.origin.x,
            y: primaryScreenMaxY - cgBounds.origin.y - cgBounds.size.height,
            width: cgBounds.size.width,
            height: cgBounds.size.height
        )
    }

    /// 计算剔除标题栏后的覆层 AppKit 位置、源纹理裁切区域与输出物理像素尺寸
    static func computeContentGeometry(
        windowBoundsCG: CGRect,
        primaryScreenMaxY: CGFloat,
        backingScaleFactor: CGFloat,
        capturedPixelSize: CGSize,
        titleBarHeightPoints: CGFloat
    ) -> UpscalingFrameGeometry {
        let clampedTitleBar = max(0, min(titleBarHeightPoints, max(0, windowBoundsCG.height - 1)))
        let contentCG = CGRect(
            x: windowBoundsCG.origin.x,
            y: windowBoundsCG.origin.y + clampedTitleBar,
            width: max(1, windowBoundsCG.width),
            height: max(1, windowBoundsCG.height - clampedTitleBar)
        )
        let overlayFrameAppKit = appKitFrame(fromCGWindowBounds: contentCG, primaryScreenMaxY: primaryScreenMaxY)

        let capW = max(1, Int(capturedPixelSize.width.rounded()))
        let capH = max(1, Int(capturedPixelSize.height.rounded()))
        let scaleX = capturedPixelSize.width / max(1, windowBoundsCG.width)
        let scaleY = capturedPixelSize.height / max(1, windowBoundsCG.height)

        let rawCropY = Int((clampedTitleBar * scaleY).rounded())
        let cropY = max(0, min(capH - 1, rawCropY))
        let cropW = max(1, min(capW, Int((contentCG.width * scaleX).rounded())))
        let cropH = max(1, min(capH - cropY, Int((contentCG.height * scaleY).rounded())))

        let effectiveScale = max(1.0, backingScaleFactor)
        let outW = max(1, Int((contentCG.width * effectiveScale).rounded()))
        let outH = max(1, Int((contentCG.height * effectiveScale).rounded()))

        return UpscalingFrameGeometry(
            overlayFrameAppKit: overlayFrameAppKit,
            sourceCropRegion: MTLRegionMake2D(0, cropY, cropW, cropH),
            outputPixelSize: (width: outW, height: outH)
        )
    }
}

/// 屏幕可见窗口快照（用于判定超分覆层是否应避让前置弹窗或其他应用窗口）
struct OnScreenWindowSnapshot: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let layer: Int
    let alpha: Double
    let boundsCG: CGRect
}

/// 覆层可见性与遮挡避让规则
enum UpscalingOverlayVisibility {
    /// 判断在给定屏幕窗口栈（按从前到后排序）下是否应当显示超分覆层
    /// - 跳过覆层自身、非标准层(layer != 0)、透明窗口(alpha <= 0.01)及微小辅助窗口(< 60x40)
    /// - 排在目标窗口之前的其他有效窗口与目标内容区重叠时自动隐藏让位（例如其他 App 覆盖或游戏弹出对话框）
    /// - 左右并排不重叠的窗口（如 Galvados 设置页）不会隐藏覆层，便于实时热切换对比
    static func shouldShowOverlay(
        targetWindowID: CGWindowID,
        targetContentBoundsCG: CGRect,
        overlayWindowID: CGWindowID?,
        onScreenWindows: [OnScreenWindowSnapshot],
        targetWindowLayer: Int = 0
    ) -> Bool {
        guard targetContentBoundsCG.width >= 100, targetContentBoundsCG.height >= 100 else {
            return false
        }
        var foundTarget = false
        for window in onScreenWindows {
            if window.windowID == targetWindowID {
                foundTarget = true
                break
            }
            if let overlayWindowID, window.windowID == overlayWindowID {
                continue
            }
            guard window.layer == targetWindowLayer, window.alpha > 0.01 else {
                continue
            }
            // 过滤 Wine 创建的 1x1 / 微小隐藏辅助窗，避免误隐藏覆层
            guard window.boundsCG.width >= 60, window.boundsCG.height >= 40 else {
                continue
            }
            let intersection = window.boundsCG.intersection(targetContentBoundsCG)
            if !intersection.isNull && intersection.width >= 8 && intersection.height >= 8 {
                return false
            }
        }
        return foundTarget
    }
}
