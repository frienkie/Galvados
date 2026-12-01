//
//  WineAudioForwarder.swift
//  GalvadosKit
//

import AVFoundation
import CoreAudio
import Foundation
import os

/// Manages process-tap audio capture for running Wine programs.
public enum WineAudioForwarding {
    public static func stop() {
        WineAudioForwarder.shared.stop()
    }
}

/// Captures one Wine process with a muted Core Audio tap and routes it through
/// AVAudioEngine's output node, which follows the current system output device.
final class WineAudioForwarder: @unchecked Sendable {
    static let shared = WineAudioForwarder()


    private struct State {
        var tapID: AudioObjectID = kAudioObjectUnknown
        var aggregateID: AudioObjectID = kAudioObjectUnknown
        var engine: AVAudioEngine?
        var lastProcessID: pid_t?
        var generation: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    private init() {}

    func start(processID: pid_t) {
        guard UserDefaults.standard.bool(forKey: "forwardWineAudioToDefaultOutput") else { return }
        let (shouldSkip, needsStop, myGeneration) = state.withLock { current -> (Bool, Bool, UInt64) in
            if current.engine != nil && current.lastProcessID == processID {
                return (true, false, current.generation)
            }
            let hasExisting = current.engine != nil || current.lastProcessID != nil
            current.generation &+= 1
            current.lastProcessID = processID
            return (false, hasExisting, current.generation)
        }
        guard !shouldSkip else { return }
        if needsStop {
            // 仅销毁已安装的旧设备，保留本次递增后的 myGeneration
            teardownInstalledResources()
        }

        var createdTapID = kAudioObjectUnknown
        var createdAggregateID = kAudioObjectUnknown
        var resourcesInstalled = false
        defer {
            if !resourcesInstalled {
                if createdAggregateID != kAudioObjectUnknown {
                    AudioHardwareDestroyAggregateDevice(createdAggregateID)
                }
                if createdTapID != kAudioObjectUnknown {
                    AudioHardwareDestroyProcessTap(createdTapID)
                }
                state.withLock { current in
                    if current.generation == myGeneration {
                        current.lastProcessID = nil
                    }
                }
            }
        }

        do {
            let processObject = try processObjectID(for: processID)
            let description = CATapDescription(stereoMixdownOfProcesses: [processObject])
            description.name = "Galvados Wine Audio"
            description.muteBehavior = .muted
            description.isPrivate = true

            try check(AudioHardwareCreateProcessTap(description, &createdTapID))
            let tapID = createdTapID

            var tapUIDRef: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let uidStatus = withUnsafeMutablePointer(to: &tapUIDRef) { uidPointer in
                AudioObjectGetPropertyData(tapID, &uidAddress, 0, nil, &uidSize, uidPointer)
            }
            try check(uidStatus)
            guard let tapUID = tapUIDRef?.takeRetainedValue() as String? else {
                throw AudioForwardError.tapUIDUnavailable
            }

            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Galvados Wine Audio Capture",
                kAudioAggregateDeviceUIDKey: "com.galvados.audio.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]]
            ]
            let aggregateStatus = AudioHardwareCreateAggregateDevice(
                aggregateDescription as CFDictionary, &createdAggregateID
            )
            try check(aggregateStatus)
            let aggregateID = createdAggregateID

            let engine = AVAudioEngine()
            guard let inputUnit = engine.inputNode.audioUnit else {
                throw AudioForwardError.inputUnavailable
            }
            var selectedDevice = aggregateID
            let deviceStatus = AudioUnitSetProperty(
                inputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &selectedDevice,
                UInt32(MemoryLayout<AudioObjectID>.size)
            )
            try check(deviceStatus)

            engine.connect(engine.inputNode, to: engine.mainMixerNode, format: nil)
            try engine.start()

            let committed = state.withLock { current -> Bool in
                guard current.generation == myGeneration else { return false }
                current.tapID = tapID
                current.aggregateID = aggregateID
                current.engine = engine
                current.lastProcessID = processID
                return true
            }
            if committed {
                resourcesInstalled = true
            } else {
                // 初始化期间已有并发的 start 或 stop 调用，立即停止本次新建的 engine（defer 销毁底层设备）
                engine.stop()
            }
        } catch {
            Logger.wineKit.error("Failed to start Wine audio forwarding: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        let resources = state.withLock { current -> (AudioObjectID, AudioObjectID, AVAudioEngine?) in
            let resources = (current.tapID, current.aggregateID, current.engine)
            current.tapID = kAudioObjectUnknown
            current.aggregateID = kAudioObjectUnknown
            current.engine = nil
            current.lastProcessID = nil
            current.generation &+= 1
            return resources
        }
        destroyResources(tapID: resources.0, aggregateID: resources.1, engine: resources.2)
    }

    private func teardownInstalledResources() {
        let resources = state.withLock { current -> (AudioObjectID, AudioObjectID, AVAudioEngine?) in
            let resources = (current.tapID, current.aggregateID, current.engine)
            current.tapID = kAudioObjectUnknown
            current.aggregateID = kAudioObjectUnknown
            current.engine = nil
            return resources
        }
        destroyResources(tapID: resources.0, aggregateID: resources.1, engine: resources.2)
    }

    private func destroyResources(tapID: AudioObjectID, aggregateID: AudioObjectID, engine: AVAudioEngine?) {
        engine?.stop()
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
    }

    private func processObjectID(for processID: pid_t) throws -> AudioObjectID {
        var pid = processID
        var processObject = kAudioObjectUnknown
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &processObject
        ))
        guard processObject != kAudioObjectUnknown else {
            throw AudioForwardError.processUnavailable
        }
        return processObject
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw AudioForwardError.coreAudio(status) }
    }
}

private enum AudioForwardError: LocalizedError {
    case processUnavailable
    case inputUnavailable
    case tapUIDUnavailable
    case coreAudio(OSStatus)

    var errorDescription: String? {
        switch self {
        case .processUnavailable: "Wine audio process is unavailable."
        case .inputUnavailable: "Audio capture input is unavailable."
        case .tapUIDUnavailable: "Core Audio did not provide a process tap identifier."
        case let .coreAudio(status): "Core Audio operation failed (\(status))."
        }
    }
}
