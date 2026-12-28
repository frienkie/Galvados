import Darwin
import Foundation
import Testing
@testable import GalvadosKit

struct WineServerLifecycleTests {
    @Test func persistentServerArgumentUsesJoinedTimeoutSeconds() {
        #expect(Wine.persistentServerIdleTimeoutSeconds == 300)
        #expect(Wine.persistentServerArgument == "-p300")
    }

    @Test func persistentServerAliveRequiresRecordedMode() {
        let now = ContinuousClock.now
        #expect(!Wine.isPersistentServerAssumedAlive(
            hasRecordedMode: false,
            activeProgramCount: 1,
            lastActivity: now,
            now: now,
            idleTimeout: .seconds(300)
        ))
    }

    @Test func persistentServerRemainsAliveWhileProgramsAreActive() {
        let past = ContinuousClock.now - .seconds(600)
        #expect(Wine.isPersistentServerAssumedAlive(
            hasRecordedMode: true,
            activeProgramCount: 1,
            lastActivity: past,
            now: .now,
            idleTimeout: .seconds(300)
        ))
    }

    @Test func persistentServerAliveTracksIdleTimeoutBoundary() {
        let base = ContinuousClock.now
        #expect(Wine.isPersistentServerAssumedAlive(
            hasRecordedMode: true,
            activeProgramCount: 0,
            lastActivity: base,
            now: base + .seconds(299),
            idleTimeout: .seconds(300)
        ))
        #expect(!Wine.isPersistentServerAssumedAlive(
            hasRecordedMode: true,
            activeProgramCount: 0,
            lastActivity: base,
            now: base + .seconds(300),
            idleTimeout: .seconds(300)
        ))
        #expect(!Wine.isPersistentServerAssumedAlive(
            hasRecordedMode: true,
            activeProgramCount: 0,
            lastActivity: base,
            now: base + .seconds(400),
            idleTimeout: .seconds(300)
        ))
    }

    @Test func persistentServerWithoutLastActivityAndNoActiveProgramsIsNotAssumedAlive() {
        #expect(!Wine.isPersistentServerAssumedAlive(
            hasRecordedMode: true,
            activeProgramCount: 0,
            lastActivity: nil,
            now: .now,
            idleTimeout: .seconds(300)
        ))
    }

    @Test func listAllProcessIDsEnumeratesFullProcessTableIncludingCurrentProcess() {
        let estimated = Int(proc_listallpids(nil, 0))
        let pids = Wine.listAllProcessIDs()
        #expect(pids.contains(getpid()))
        #expect(pids.contains(getppid()))
        // proc_listallpids 返回值为 PID 个数而非字节数，返回数量应与预估处于同一量级
        #expect(pids.count >= max(1, estimated / 2))
    }
}
