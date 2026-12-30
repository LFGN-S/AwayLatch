import Foundation
import IOBluetooth

/// A menu snapshot. The paired list and Core Bluetooth have different identifiers.
struct LEDeviceInfo {
    let name: String
    let rssi: Int?

    var connected = false

    @MainActor
    static func pairedDevices() -> [LEDeviceInfo] {
        let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        return uniquePaired(devices.map { ($0.addressString, $0.nameOrAddress ?? "", $0.isConnected()) })
    }

    // Some Macs return the same paired address twice. Never merge distinct devices
    // by name or use a system address as a substitute for a Core Bluetooth UUID.
    static func uniquePaired(_ rows: [(address: String?, name: String, connected: Bool)]) -> [LEDeviceInfo] {
        var indices = [String: Int]()
        var paired = [LEDeviceInfo]()
        for row in rows {
            let name = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let address = (row.address ?? "").uppercased().filter { $0 != "-" && $0 != ":" }
            if address.count == 12, address.allSatisfy(\.isHexDigit),
               address != "000000000000", address != "FFFFFFFFFFFF" {
                if let i = indices[address] {
                    if row.connected { paired[i].connected = true }
                    continue
                }
                indices[address] = paired.count
            }
            paired.append(LEDeviceInfo(name: name, rssi: nil, connected: row.connected))
        }
        return paired.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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
