import CoreFoundation
import Foundation

// IOReport is a private macOS library (the one powermetrics, asitop and macmon read). It needs no
// admin rights. Apple's power counters for the Media Engine read 0 on Apple silicon, but the memory
// controller reports how much traffic each hardware block moves, which is a good activity meter.

@_silgen_name("IOReportCopyChannelsInGroup")
private func IOReportCopyChannelsInGroup(_ group: CFString?, _ subgroup: CFString?, _ a: UInt64, _ b: UInt64,
                                         _ c: UInt64) -> Unmanaged<CFMutableDictionary>?
@_silgen_name("IOReportCreateSubscription")
private func IOReportCreateSubscription(_ a: UnsafeRawPointer?, _ channels: CFMutableDictionary,
                                        _ subscribed: UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>,
                                        _ b: UInt64, _ c: CFTypeRef?) -> OpaquePointer?
@_silgen_name("IOReportCreateSamples")
private func IOReportCreateSamples(_ subscription: OpaquePointer, _ channels: CFMutableDictionary,
                                   _ c: CFTypeRef?) -> Unmanaged<CFDictionary>?
@_silgen_name("IOReportCreateSamplesDelta")
private func IOReportCreateSamplesDelta(_ a: CFDictionary, _ b: CFDictionary, _ c: CFTypeRef?) -> Unmanaged<CFDictionary>?
@_silgen_name("IOReportChannelGetChannelName")
private func IOReportChannelGetChannelName(_ channel: CFDictionary) -> Unmanaged<CFString>?
@_silgen_name("IOReportChannelGetFormat")
private func IOReportChannelGetFormat(_ channel: CFDictionary) -> Int32
@_silgen_name("IOReportStateGetCount")
private func IOReportStateGetCount(_ channel: CFDictionary) -> Int32
@_silgen_name("IOReportStateGetNameForIndex")
private func IOReportStateGetNameForIndex(_ channel: CFDictionary, _ index: Int32) -> Unmanaged<CFString>?
@_silgen_name("IOReportStateGetResidency")
private func IOReportStateGetResidency(_ channel: CFDictionary, _ index: Int32) -> Int64

/// Memory traffic (GB/s) of the Media Engine's decoder and encoder, the scaler and the GPU,
/// from the "PMP / DCS BW" histograms. Measured on an M5 Ultra; other chips may name things differently.
final class HardwareTraffic {
    enum Block: String, CaseIterable {
        case decoder = "AVD RD+WR"
        case encoder = "AVE RD+WR"
        case scaler = "MSR RD+WR"
        case gpu = "AGX RD+WR"
    }

    private let subscription: OpaquePointer
    private let channels: CFMutableDictionary
    private var last: CFDictionary

    init?() {
        guard let all = IOReportCopyChannelsInGroup("PMP" as CFString, "DCS BW" as CFString, 0, 0, 0)?
            .takeRetainedValue() else { return nil }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let subscription = IOReportCreateSubscription(nil, all, &subscribed, 0, nil),
              let channels = subscribed?.takeRetainedValue(),
              let first = IOReportCreateSamples(subscription, channels, nil)?.takeRetainedValue() else { return nil }
        self.subscription = subscription
        self.channels = channels
        last = first
    }

    /// Average GB/s per block since the previous call. A block missing from the result was idle.
    func sample() -> [Block: Double] {
        guard let now = IOReportCreateSamples(subscription, channels, nil)?.takeRetainedValue(),
              let delta = IOReportCreateSamplesDelta(last, now, nil)?.takeRetainedValue() else { return [:] }
        last = now
        var result: [Block: Double] = [:]
        let list = (delta as NSDictionary)["IOReportChannels"] as? [CFDictionary] ?? []
        for channel in list {
            // Format 2 = state histogram; states are named "1GB/s", "2GB/s", …
            guard IOReportChannelGetFormat(channel) == 2,
                  let name = IOReportChannelGetChannelName(channel)?.takeUnretainedValue() as String?,
                  let block = Block(rawValue: name) else { continue }
            var weighted = 0.0
            var total = 0.0
            for index in 0..<IOReportStateGetCount(channel) {
                let state = (IOReportStateGetNameForIndex(channel, index)?.takeUnretainedValue() as String? ?? "")
                    .trimmingCharacters(in: .whitespaces)
                let gigabytes = Double(state.replacingOccurrences(of: "GB/s", with: "")) ?? 0
                let residency = Double(IOReportStateGetResidency(channel, index))
                weighted += gigabytes * residency
                total += residency
            }
            result[block] = total > 0 ? weighted / total : 0
        }
        return result
    }
}
