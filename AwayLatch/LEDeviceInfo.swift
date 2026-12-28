import Foundation
import IOBluetooth

/// A menu snapshot. The paired list and Core Bluetooth have different identifiers.
struct LEDeviceInfo {
    let name: String
    let rssi: Int?

    @MainActor
    static func pairedNames() -> [String] {
        let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        return devices.compactMap { device -> String? in
            let label = device.nameOrAddress?.trimmingCharacters(in: .whitespacesAndNewlines)
            return label?.isEmpty == false ? label : nil
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    // A unique name can suggest a row. Never infer a Bluetooth address or persist a pairing.
    static func nameHints(paired: [String], nearby: [UUID: LEDeviceInfo]) -> (rows: [Int: UUID], duplicates: Set<UUID>) {
        let rows = Dictionary(grouping: paired.indices) { nameKey(paired[$0]) }
        let candidates = Dictionary(grouping: nearby) { nameKey($0.value.name) }
        var hints: [Int: UUID] = [:]
        var duplicates = Set<UUID>()
        for (key, matches) in candidates {
            if matches.count > 1 {
                duplicates.formUnion(matches.map(\.key))
            } else if !key.isEmpty, let indices = rows[key], indices.count == 1 {
                hints[indices[0]] = matches[0].key
            }
        }
        return (hints, duplicates)
    }
}
