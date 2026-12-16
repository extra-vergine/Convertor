import ConverterCore
import Darwin
import Foundation
import IOKit
import Observation
import SwiftUI

/// Samples, once a second: whole-Mac CPU load, GPU load (IOAccelerator registry), and the memory
/// traffic of the Media Engine decoder and encoder, the scaler and the GPU (IOReport). No admin rights.
@MainActor @Observable
final class SystemMonitor {
    enum Meter: String, CaseIterable, Identifiable {
        case cpu = "CPU"
        case gpu = "GPU"
        case decoder = "Media Engine · decode"
        case encoder = "Media Engine · encode"
        case scaler = "Scaler"
        var id: Self { self }

        var color: Color {
            switch self {
            case .cpu: .blue
            case .gpu: .green
            case .decoder: .orange
            case .encoder: .red
            case .scaler: .purple
            }
        }
    }

    static let historyLength = 60

    /// Last 60 seconds per meter, each value 0...1 (traffic meters are scaled to the highest seen).
    private(set) var history: [Meter: [Double]] = [:]
    /// What the label shows: "34%" or "14.2 GB/s".
    private(set) var readout: [Meter: String] = [:]

    private var timer: Timer?
    private let traffic = HardwareTraffic()
    private var peak: [Meter: Double] = [.decoder: 16, .encoder: 5, .scaler: 8]
    private var lastCPUTicks: (busy: UInt64, total: UInt64)?

    var hasTrafficCounters: Bool { traffic != nil }

    func start() {
        guard timer == nil else { return }
        history = [:]
        _ = traffic?.sample() // reset the delta window
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func sample() {
        if let cpu = Self.cpuLoad(since: &lastCPUTicks) {
            record(.cpu, cpu, text: String(format: "%.0f%%", cpu * 100))
        }
        if let gpu = Self.gpuUtilization() {
            record(.gpu, gpu, text: String(format: "%.0f%%", gpu * 100))
        }
        if let traffic {
            let blocks = traffic.sample()
            for (meter, block) in [(Meter.decoder, HardwareTraffic.Block.decoder), (.encoder, .encoder), (.scaler, .scaler)] {
                // The counters step in 1 GB/s; ≤ 1 is background use (e.g. the display), so show it as idle.
                let raw = blocks[block] ?? 0
                let value = raw <= 1 ? 0 : raw
                peak[meter] = max(peak[meter] ?? 1, value)
                record(meter, value / (peak[meter] ?? 1), text: String(format: "%.1f GB/s", value))
            }
        }
    }

    private func record(_ meter: Meter, _ value: Double, text: String) {
        var values = history[meter] ?? []
        values.append(min(max(value, 0), 1))
        if values.count > Self.historyLength { values.removeFirst(values.count - Self.historyLength) }
        history[meter] = values
        readout[meter] = text
    }

    /// Share of all cores busy since the previous call (whole Mac).
    private static func cpuLoad(since last: inout (busy: UInt64, total: UInt64)?) -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let now = (busy: user + system + nice, total: user + system + nice + idle)
        defer { last = now }
        guard let last, now.total > last.total else { return nil }
        return Double(now.busy - last.busy) / Double(now.total - last.total)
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
    let job: Job?
    let monitor: SystemMonitor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 24) {
                stat("Speed", job?.live.map { String(format: "%.0f fps", $0.fps) } ?? "–")
                stat("Time left", job?.live?.secondsLeft.map(Self.format) ?? "–")
                stat("Frames", job?.live.map { "\($0.frames)" } ?? "–")
                Spacer()
            }
            ForEach(SystemMonitor.Meter.allCases) { meter in
                if meter == .cpu || meter == .gpu || monitor.hasTrafficCounters {
                    row(meter)
                }
            }
            Text("CPU and GPU show load; the Media Engine and scaler show their memory traffic, scaled to the highest seen.")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }

    private func row(_ meter: SystemMonitor.Meter) -> some View {
        HStack(spacing: 8) {
            Text(meter.rawValue).font(.callout).frame(width: 150, alignment: .leading)
            Sparkline(values: monitor.history[meter] ?? [], color: meter.color)
                .frame(height: 22)
            Text(monitor.readout[meter] ?? "–")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .trailing)
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit())
        }
    }

    private static func format(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// A filled line graph of the last 60 samples (0...1), newest on the right.
struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let step = size.width / CGFloat(SystemMonitor.historyLength - 1)
            let start = size.width - CGFloat(max(values.count - 1, 0)) * step
            let points = values.enumerated().map { index, value in
                CGPoint(x: start + CGFloat(index) * step, y: size.height * (1 - value))
            }
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.06))
                if let first = points.first, let last = points.last {
                    Path { path in
                        path.move(to: CGPoint(x: first.x, y: size.height))
                        points.forEach { path.addLine(to: $0) }
                        path.addLine(to: CGPoint(x: last.x, y: size.height))
                        path.closeSubpath()
                    }
                    .fill(color.opacity(0.25))
                    Path { path in
                        path.move(to: first)
                        points.dropFirst().forEach { path.addLine(to: $0) }
                    }
                    .stroke(color, lineWidth: 1.5)
                }
            }
        }
    }
}
