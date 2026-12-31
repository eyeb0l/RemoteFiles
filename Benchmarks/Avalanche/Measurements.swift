#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Citadel
import Darwin
import Foundation
@testable import RemoteFilesCore

struct ProcessSample {
    private let cpu: Double
    private let main: UInt64
    private let resource: rusage_info_v6?
    private let unixCalls: Int32?

    @MainActor init() {
        precondition(Thread.isMainThread)
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        func milliseconds(_ t: timeval) -> Double { Double(t.tv_sec) * 1_000 + Double(t.tv_usec) / 1_000 }
        cpu = milliseconds(usage.ru_utime) + milliseconds(usage.ru_stime)
        main = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        resource = result == 0 ? info : nil
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout.size(ofValue: task))
        unixCalls = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &task, size) == size ? task.pti_syscalls_unix : nil
    }

    func changes(since start: Self) -> [String: Double] {
        var result = ["cpuMS": cpu - start.cpu, "mainThreadCPUMS": Double(main - start.main) / 1e6]
        if let a = start.resource, let b = resource {
            result["initialFootprintBytes"] = Double(a.ri_phys_footprint)
            result["processPeakFootprintBytes"] = Double(b.ri_lifetime_max_phys_footprint)
            result["logicalWriteBytes"] = Double(b.ri_logical_writes) - Double(a.ri_logical_writes)
            result["diskReadBytes"] = Double(b.ri_diskio_bytesread) - Double(a.ri_diskio_bytesread)
            result["diskWriteBytes"] = Double(b.ri_diskio_byteswritten) - Double(a.ri_diskio_byteswritten)
            if b.ri_energy_nj > a.ri_energy_nj {
                result["processEnergyJ"] = Double(b.ri_energy_nj - a.ri_energy_nj) / 1e9
            }
        }
        if let a = start.unixCalls, let b = unixCalls { result["unixSystemCalls"] = Double(b - a) }
        return result
    }
}

/// A single tick in flight. Count late main-actor turns, never report them as rendered frames.
@MainActor final class MainActorProbe {
    private var next = ContinuousClock.now
    private var maximum: Double = 0
    private var samples = 0, late = 0
    private var task: Task<Void, Never>?

    func start() {
        next = .now + .milliseconds(16)
        task = Task { [weak self] in
            while let target = self?.next {
                do { try await Task.sleep(until: target, clock: .continuous) } catch { break }
                if Task.isCancelled { break }
                self?.tick()
            }
        }
    }

    private func tick() {
        let now = ContinuousClock.now
        guard now >= next else { return }
        let delay = (now - next) / .milliseconds(1)
        maximum = max(maximum, delay)
        if delay >= 16 { late += 1 }
        samples += 1
        next = now + .milliseconds(16)
    }

    func stop() -> [String: Double] {
        task?.cancel()
        tick()
        return ["mainTicks": Double(samples), "mainTicksOver16msLate": Double(late), "maxMainDelayMS": maximum]
    }
}

/// Small critical section shared by the walk, the main actor and transfer workers.
final class Timeline: @unchecked Sendable {
    let origin = ContinuousClock.now
    private let lock = NSLock()
    private var events: [String: Double] = [:]
    private var first: Double?, last: Double?
    private var peak = 0, updates = 0

    var elapsed: Double { (ContinuousClock.now - origin) / .milliseconds(1) }
    func mark(_ label: String) { lock.withLock { events[label] = elapsed } }
    func published(active: Int) { lock.withLock { peak = max(peak, active); updates += 1 } }
    func completed() {
        lock.withLock {
            let time = elapsed
            if first == nil { first = time }
            last = time
        }
    }
    func snapshot() -> [String: Double] {
        lock.withLock {
            var result = events
            result["firstMS"] = first
            result["lastMS"] = last
            if updates > 0 { result["peakActiveRows"] = Double(peak) }
            result["publications"] = Double(updates)
            return result
        }
    }
}

struct AvalancheResult: Encodable {
    let schema = 2
    let settings: [String: Int]
    let times: [String: Double]
    let resources: [String: Double]
    let requests: SFTPRequestMetrics.Snapshot?
    let persistence: QueuePersistenceMetrics.Snapshot?
    let browseMS: [Double]
    let trailingBrowseMS: Double?
}
#endif
