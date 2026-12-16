import ConverterCore
import Darwin
import Foundation
import IOKit
import Observation
import SwiftUI

/// Samples GPU load (from the IOAccelerator registry, no admin rights needed) and this app's CPU use.
/// macOS does not publish Media Engine load to apps, so the monitor shows encoder speed instead.
@MainActor @Observable
final class SystemMonitor {
    /// 0...1, nil if macOS doesn't report it.
    private(set) var gpu: Double?
    /// This app's CPU time as a share of all cores, 0...1.
    private(set) var cpu: Double = 0

    private var timer: Timer?
    private var lastCPUTime = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    private var lastWallTime = clock_gettime_nsec_np(CLOCK_MONOTONIC)

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func sample() {
        let cpuTime = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let wallTime = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        if wallTime > lastWallTime {
            cpu = min(Double(cpuTime - lastCPUTime) / Double(wallTime - lastWallTime) / cores, 1)
        }
        lastCPUTime = cpuTime
        lastWallTime = wallTime
        gpu = Self.gpuUtilization()
    }

    private static func gpuUtilization() -> Double? {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator)
                == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var result: Double?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let property = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString,
                                                              kCFAllocatorDefault, 0)?.takeRetainedValue(),
               let stats = property as? [String: Any],
               let percent = stats["Device Utilization %"] as? NSNumber {
                result = max(result ?? 0, percent.doubleValue / 100)
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return result
    }
}

struct MonitorView: View {
    let job: Job
    let monitor: SystemMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 24) {
                stat("Speed", job.live.map { String(format: "%.0f fps", $0.fps) } ?? "–")
                stat("Time left", job.live?.secondsLeft.map(Self.format) ?? "–")
                stat("Frames", job.live.map { "\($0.frames)" } ?? "–")
                Spacer()
            }
            meter("GPU", monitor.gpu)
            meter("CPU", monitor.cpu, note: "this app")
            HStack(spacing: 6) {
                Text("Media Engine").frame(width: 92, alignment: .leading)
                Text(job.settings.encoder == .mediaEngine ? "decoding + encoding" : "decoding (encoding on CPU)")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .font(.callout)
            .help("macOS doesn't let apps read the Media Engine's load, so the speed above is the best gauge.")
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit())
        }
    }

    private func meter(_ title: String, _ value: Double?, note: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).frame(width: 92, alignment: .leading)
            ProgressView(value: value ?? 0).frame(maxWidth: .infinity)
            Text(value.map { String(format: "%3.0f%%", $0 * 100) } ?? "n/a")
                .monospacedDigit().frame(width: 44, alignment: .trailing)
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .font(.callout)
    }

    private static func format(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
