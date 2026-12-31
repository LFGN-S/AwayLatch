import Cocoa
import LocalAuthentication
import ServiceManagement
import UserNotifications

private let appLog = ActivityLog(category: "Application")

func t(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

/// Informational content has its own labels. Permission requests remain standard menu commands.
private final class StatusHeader: NSView {
    private let dot = NSImageView()
    private let heading = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = .width
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        dot.imageScaling = .scaleProportionallyUpOrDown
        dot.setAccessibilityElement(false)
        heading.font = .systemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .semibold)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        addSubview(dot)
        for label in [heading, detail] {
            label.lineBreakMode = .byTruncatingMiddle
            label.autoresizingMask = .width
            addSubview(label)
        }
    }

    required init?(coder: NSCoder) { nil }

    func update(_ title: String, detail subtitle: String, color: NSColor) {
        dot.contentTintColor = color
        guard title != heading.stringValue || subtitle != detail.stringValue else { return }
        heading.stringValue = title
        detail.stringValue = subtitle
        detail.isHidden = subtitle.isEmpty
        let width = max(220, min(340, ceil(max(heading.intrinsicContentSize.width, detail.intrinsicContentSize.width)) + 48))
        let y: CGFloat = subtitle.isEmpty ? 6 : 21
        setFrameSize(NSSize(width: width, height: y + 24))
        dot.frame = NSRect(x: 14, y: y + 5, width: 9, height: 9)
        heading.frame = NSRect(x: 30, y: y, width: width - 42, height: 18)
        detail.frame = NSRect(x: 30, y: 5, width: width - 42, height: 16)
    }
}

@MainActor
private enum MonitoringOption: String {
    case threshold = "lockRSSI"
    case confirmation = "departureConfirmationTime"

    var presets: [Int] { self == .threshold ? BLE.thresholds : BLE.confirmationOptions }
    var range: ClosedRange<Int> { self == .threshold ? BLE.thresholdRange : BLE.confirmationRange }
    var fallback: Int { self == .threshold ? BLE.defaultThreshold : BLE.defaultConfirmation }
    var title: String { t(self == .threshold ? "lock_rssi" : "departure_confirmation_time") }

    func formatted(_ value: Int) -> String {
        String(format: t(self == .threshold ? "signal_value" : "seconds"), value)
            .replacingOccurrences(of: "-", with: "−")
    }

    func parse(_ input: String) -> Int? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: .current)
        if self == .threshold, text.first == "-" || text.first == "−" { text.removeFirst() }
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }), let magnitude = Int(text) else { return nil }
        let value = self == .threshold ? -magnitude : magnitude
        return range.contains(value) ? value : nil
    }
}

/// A modeless editor keeps the existing monitoring run loop active while typing.
private final class ValueEditor: NSPanel, NSTextFieldDelegate {
    private let field = NSTextField()
    private let sign = NSTextField(labelWithString: t("minus_sign"))
    private let unit = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private let save = NSButton(title: t("save"), target: nil, action: nil)
    private var option = MonitoringOption.threshold
    private var commit: ((Int) -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 304, height: 132),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        field.delegate = self
        field.controlSize = .large
        field.font = .monospacedDigitSystemFont(ofSize: 19, weight: .medium)
        field.alignment = .center
        sign.font = .systemFont(ofSize: 19)
        unit.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hint.textColor = .systemRed
        let cancel = NSButton(title: t("cancel"), target: self, action: #selector(cancelOperation(_:)))
        cancel.keyEquivalent = "\u{1b}"
        save.target = self
        save.action = #selector(submit)
        save.keyEquivalent = "\r"
        let actions = NSStackView(views: [cancel, save])
        actions.spacing = 8
        guard let view = contentView else { return }
        for child in [sign, field, unit, hint, actions] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            field.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            field.topAnchor.constraint(equalTo: view.topAnchor, constant: 19),
            field.widthAnchor.constraint(equalToConstant: 102),
            sign.trailingAnchor.constraint(equalTo: field.leadingAnchor, constant: -6),
            sign.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            unit.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 8),
            unit.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 7),
            actions.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18),
            actions.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            save.widthAnchor.constraint(greaterThanOrEqualToConstant: 80)
        ])
        initialFirstResponder = field
    }

    func present(_ option: MonitoringOption, value: Int, commit: @escaping (Int) -> Void) {
        self.option = option
        self.commit = commit
        title = option.title
        field.setAccessibilityLabel(title)
        sign.isHidden = option != .threshold
        unit.stringValue = t(option == .threshold ? "dbm_unit" : "seconds_unit")
        hint.stringValue = String(format: t("custom_range"), option.formatted(option.range.lowerBound),
                                  option.formatted(option.range.upperBound))
        field.stringValue = String(abs(value))
        validateInput()
        if !isVisible { center() }
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
        field.selectText(nil)
    }

    private func validateInput() {
        let value = option.parse(field.stringValue)
        // A pasted sign is already shown outside the field.
        if option == .threshold, let value, field.stringValue.contains(where: { "-−－".contains($0) }) {
            field.stringValue = String(abs(value))
        }
        save.isEnabled = value != nil
        hint.isHidden = save.isEnabled
    }

    func controlTextDidChange(_ notification: Notification) { validateInput() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            guard let current = option.parse(field.stringValue) else { return true }
            let next = current + (selector == #selector(NSResponder.moveUp(_:)) ? 1 : -1)
            if option.range.contains(next) {
                field.stringValue = String(abs(next))
                validateInput()
                field.selectText(nil)
            }
        case #selector(NSResponder.insertNewline(_:)): submit()
        case #selector(NSResponder.cancelOperation(_:)): cancelOperation(nil)
        default: return false
        }
        return true
    }

    // This menu bar app has no Edit menu to route standard text shortcuts.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let editor = field.currentEditor() {
            switch event.charactersIgnoringModifiers {
            case "v": editor.paste(nil)
            case "c": editor.copy(nil)
            case "x": editor.cut(nil)
            case "a": editor.selectAll(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc private func submit() {
        guard let value = option.parse(field.stringValue) else { validateInput(); return }
        let action = commit
        close()
        action?(value)
    }

    override func cancelOperation(_ sender: Any?) { close() }

    override func close() {
        commit = nil
        super.close()
    }
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate, BLEDelegate {
    private struct Departure {
        let uuid: UUID
        let name: String
        let trigger: ActivityLog.Lock.Trigger
        var reason: DepartureReason { trigger.reason }
    }

    private struct LockRequest {
        var departures: [Departure] // Empty only for the manual debug action.
        let usingSaver: Bool
        let startedAt = ProcessInfo.processInfo.systemUptime
        var expiresAt: TimeInterval { startedAt + (usingSaver ? 65 : 10) }
        var waiting = false
        var submitted = false
        var retried = false
        var sawSaver = false
        // Non-nil only during the short lock-state recheck after the saver exits.
        var afterSaverExit: [Departure]?
    }

    private static let screenDidLock = Notification.Name("com.apple.screenIsLocked")
    private static let screenDidUnlock = Notification.Name("com.apple.screenIsUnlocked")
    private lazy var valueEditor = ValueEditor()
    private var settingsPending = false
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let ble = BLE()
    private let mainMenu = NSMenu()
    private let deviceMenu = NSMenu()
    private let lockRSSIMenu = NSMenu()
    private let confirmationMenu = NSMenu()
    private let historyMenu = NSMenu()
    private var cachedHistory: ActivityLog.History?
    private var historyDay: Date?
    private var readingHistory = false
    private var historyDirty = false
    private var historyWindow: NSPanel?
    private let monitorMenuItem = NSMenuItem()
    private let statusHeader = StatusHeader(frame: .zero)
    private let lockRSSIItem = NSMenuItem()
    private let confirmationItem = NSMenuItem()
    private var loginItem: NSMenuItem?
    private var loginError = false
    private let prefs = UserDefaults.standard
    private lazy var monitoringIcon = loadStatusIcon("StatusBarConnected")
    private lazy var waitingIcon = loadStatusIcon("StatusBarDisconnected")
    private lazy var showAllButton = NSButton(checkboxWithTitle: t("show_all_nearby_devices"),
                                              target: self, action: #selector(toggleShowAllNearbyDevices(_:)))
    private lazy var showAllItem: NSMenuItem = {
        let button = showAllButton
        // Use the system checkbox metrics to align its label with the menu text column.
        button.controlSize = .small
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        button.sizeToFit()
        let size = button.frame.size
        let x = 30 - (button.cell?.titleRect(forBounds: button.bounds).minX ?? 18)
        let height = max(24, size.height + 4)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: x + size.width + 14, height: height))
        button.setFrameOrigin(NSPoint(x: x, y: (height - size.height) / 2))
        view.addSubview(button)

        let item = NSMenuItem(title: button.title, action: nil, keyEquivalent: "")
        item.view = view
        return item
    }()

    private var deviceMenuItems: [UUID: NSMenuItem] = [:]
    private var pairedMenuItems: [(info: LEDeviceInfo, item: NSMenuItem)] = []
    private var listedDevices: [UUID: LEDeviceInfo] = [:]
    private var displayedReady = Set<UUID>()
    private var pairingRefreshTimer: Timer?
    private var deviceNames: [String: String] = [:]
    private var isDeviceMenuOpen = false
    private var wakeTimer: Timer?
    private var sleeping = false
    private var activeSession = true
    private var authenticatingQuit = false
    private var isQuittingValidated = false
    private var isSystemPoweringOff = false
    private var pendingLock: LockRequest?
    private var lockCheckTimer: Timer?
    private var saverObservation: NSKeyValueObservation?
    private var failedLock: LockRequest?
    private var activityToken: NSObjectProtocol?

    static func main() {
        if let bundleIdentifier = Bundle.main.bundleIdentifier {
            // Leave the existing, authenticated instance in control of Bluetooth.
            let current = NSRunningApplication.current
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            if others.contains(where: {
                $0.processIdentifier != current.processIdentifier && !$0.isTerminated &&
                ($0.isFinishedLaunching || $0.processIdentifier < current.processIdentifier)
            }) { return }
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    private var showAllNearbyDevices: Bool {
        prefs.bool(forKey: "showAllNearbyDevices")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === mainMenu {
            updateScreenState(isScreenLocked())
            updateSettingTitles()
            refreshLoginItem()
            ActivityLog.maintain()
        } else if menu === deviceMenu {
            if !isDeviceMenuOpen {
                rebuildDeviceMenu()
            }
        } else if menu === historyMenu {
            loadHistory()
        } else if menu === lockRSSIMenu {
            updateOptions(menu, for: .threshold)
        } else if menu === confirmationMenu {
            updateOptions(menu, for: .confirmation)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === deviceMenu {
            isDeviceMenuOpen = true
            ble.startScanning()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === deviceMenu {
            isDeviceMenuOpen = false
            pairingRefreshTimer?.invalidate()
            pairingRefreshTimer = nil
            ble.stopScanning()
        }
    }

    private func name(for uuid: UUID) -> String {
        deviceNames[uuid.uuidString] ?? ble.knownName(for: uuid) ?? uuid.uuidString
    }

    private func rebuildDeviceMenu() {
        deviceMenu.removeAllItems()
        deviceMenuItems.removeAll()
        pairedMenuItems.removeAll()
        listedDevices.removeAll()
        displayedReady = ble.nearbyUUIDs

        let connected = ble.connectedPeripherals()
        let connectedIDs = Set(connected.map(\.identifier))
        let selected = ble.monitoredUUIDs.sorted {
            let comparison = name(for: $0).localizedStandardCompare(name(for: $1))
            return comparison == .orderedSame ? $0.uuidString < $1.uuidString : comparison == .orderedAscending
        }
        for uuid in selected {
            let device = LEDeviceInfo(name: name(for: uuid), rssi: ble.statusRSSI(for: uuid), connected: connectedIDs.contains(uuid))
            let item = NSMenuItem()
            configureDeviceItem(item, uuid: uuid, name: device.name, info: device)
            item.state = .on
            listedDevices[uuid] = device
            deviceMenuItems[uuid] = item
            deviceMenu.addItem(item)
        }
        if !selected.isEmpty {
            deviceMenu.addItem(.separator())
        }

        showAllButton.state = showAllNearbyDevices ? .on : .off
        deviceMenu.addItem(showAllItem)

        for info in LEDeviceInfo.pairedDevices() {
            let item = NSMenuItem(title: deviceTitle(info.name, info: info), action: nil, keyEquivalent: "")
            item.isEnabled = false
            pairedMenuItems.append((info, item))
            deviceMenu.addItem(item)
        }
        for p in connected where !ble.monitoredUUIDs.contains(p.identifier) {
            let name = p.name.flatMap { $0.isEmpty ? nil : $0 } ?? p.identifier.uuidString
            updateNearbyDevice(p.identifier, info: LEDeviceInfo(name: name, rssi: nil, connected: true))
        }
        for device in ble.devices.values.sorted(by: { $0.rssi > $1.rssi }) where !ble.monitoredUUIDs.contains(device.uuid) {
            updateNearbyDevice(device.uuid, info: LEDeviceInfo(name: device.displayName, rssi: device.rssi,
                                                              connected: connectedIDs.contains(device.uuid)))
        }
        updatePairingRows()
    }

    private func signalValue(_ rssi: Int) -> String {
        MonitoringOption.threshold.formatted(rssi)
    }

    private func deviceTitle(_ name: String, info: LEDeviceInfo, selected: UUID? = nil) -> String {
        var parts = [name]
        let waiting = ble.isMonitoring && selected.map { !ble.nearbyUUIDs.contains($0) } == true
        if let rssi = info.rssi {
            parts.append(signalValue(rssi))
            if waiting { parts.append(t("waiting_nearby")) }
        } else if waiting {
            parts.append(t(info.connected ? "no_reading" : "waiting_nearby"))
        } else {
            parts.append(t(info.connected ? "device_connected" : "not_detected"))
        }
        return parts.joined(separator: " · ")
    }

    private func configureDeviceItem(_ item: NSMenuItem, uuid: UUID, name: String, info: LEDeviceInfo) {
        let title = deviceTitle(name, info: info, selected: ble.monitoredUUIDs.contains(uuid) ? uuid : nil)
        if item.title != title { item.title = title }
        if item.representedObject as? String != uuid.uuidString {
            item.action = #selector(selectDevice(_:))
            item.target = self
            item.representedObject = uuid.uuidString
            item.isEnabled = true
        }
    }

    @discardableResult
    private func updateNearbyDevice(_ uuid: UUID, info snapshot: LEDeviceInfo) -> Bool {
        if let previous = listedDevices[uuid], previous.name == snapshot.name,
           previous.connected == snapshot.connected, previous.rssi != nil || snapshot.rssi == nil {
            return false
        }
        listedDevices[uuid] = snapshot
        let existing = deviceMenuItems[uuid]
        let item = existing ?? NSMenuItem()
        configureDeviceItem(item, uuid: uuid, name: snapshot.name, info: snapshot)
        if existing == nil {
            item.isHidden = true
            deviceMenuItems[uuid] = item
            deviceMenu.addItem(item)
        }
        return true
    }

    private func updatePairingRows() {
        pairingRefreshTimer?.invalidate()
        pairingRefreshTimer = nil
        let selected = ble.monitoredUUIDs
        let hints = LEDeviceInfo.nameHints(paired: pairedMenuItems.map(\.info.name), nearby: listedDevices)
        for (index, row) in pairedMenuItems.enumerated() {
            if let uuid = hints.rows[index], var device = listedDevices[uuid] {
                device.connected = row.info.connected || device.connected
                configureDeviceItem(row.item, uuid: uuid, name: device.name, info: device)
                row.item.toolTip = t("name_match")
                row.item.isHidden = selected.contains(uuid)
            } else {
                row.item.isHidden = false
                if row.item.representedObject != nil {
                    row.item.title = deviceTitle(row.info.name, info: row.info)
                    row.item.toolTip = nil
                    row.item.action = nil
                    row.item.representedObject = nil
                    row.item.isEnabled = false
                }
            }
        }
        let matched = Set(hints.rows.values)
        let showAll = showAllNearbyDevices
        for (uuid, item) in deviceMenuItems {
            item.isHidden = !selected.contains(uuid) && (!showAll || matched.contains(uuid))
            if !item.isHidden, let device = listedDevices[uuid] {
                let label = hints.duplicates.contains(uuid) ? "\(device.name) · \(uuid.uuidString.prefix(8))" : device.name
                configureDeviceItem(item, uuid: uuid, name: label, info: device)
            }
        }
    }

    // Refresh on readiness or availability changes, never on each RSSI fluctuation.
    private func refreshSelectedRows(connectionChanged: UUID? = nil) {
        guard isDeviceMenuOpen else { return }
        let changed = ble.monitoredUUIDs.filter { uuid in
            guard let info = listedDevices[uuid] else { return false }
            return connectionChanged == uuid || displayedReady.contains(uuid) != ble.nearbyUUIDs.contains(uuid)
                || (info.rssi == nil) != (ble.statusRSSI(for: uuid) == nil)
        }
        guard !changed.isEmpty else { return }
        displayedReady = ble.nearbyUUIDs
        let connected = Set(ble.connectedPeripherals().map(\.identifier))
        for uuid in changed {
            guard let old = listedDevices[uuid] else { continue }
            listedDevices[uuid] = LEDeviceInfo(name: old.name, rssi: ble.statusRSSI(for: uuid),
                                               connected: connected.contains(uuid))
        }
        updatePairingRows()
    }

    func connectionDidChange(_ uuid: UUID) {
        refreshSelectedRows(connectionChanged: uuid)
    }

    func deviceDiscovered(_ device: Device) {
        let isSelected = ble.monitoredUUIDs.contains(device.uuid)
        guard isSelected || isDeviceMenuOpen else { return }
        let label = device.displayName
        if isSelected {
            let identifier = device.uuid.uuidString
            if label != identifier, deviceNames[identifier] != label {
                deviceNames[identifier] = label
                prefs.set(deviceNames, forKey: "selectedDeviceNames")
            }
        }
        guard isDeviceMenuOpen else { return }
        let reading = isSelected && ble.isMonitoring ? ble.statusRSSI(for: device.uuid) : device.rssi
        let snapshot = LEDeviceInfo(name: label, rssi: reading, connected: listedDevices[device.uuid]?.connected == true)
        guard updateNearbyDevice(device.uuid, info: snapshot), pairingRefreshTimer == nil else { return }
        // Nearby advertisements can arrive in bursts while AppKit is tracking the menu.
        let timer = Timer(timeInterval: 0.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pairingRefreshTimer = nil
                if self.isDeviceMenuOpen {
                    self.updatePairingRows()
                }
            }
        }
        pairingRefreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func toggleShowAllNearbyDevices(_ sender: NSButton) {
        prefs.set(sender.state == .on, forKey: "showAllNearbyDevices")
        updatePairingRows()
    }

    @objc private func selectDevice(_ sender: NSMenuItem) {
        guard let identifier = sender.representedObject as? String, let uuid = UUID(uuidString: identifier) else { return }
        var selected = ble.monitoredUUIDs
        if selected.remove(uuid) != nil {
            deviceNames.removeValue(forKey: identifier)
        } else {
            selected.insert(uuid)
            if let label = listedDevices[uuid]?.name ?? ble.devices[uuid]?.displayName, label != identifier {
                deviceNames[identifier] = label
            }
        }
        prefs.set(selected.map(\.uuidString).sorted(), forKey: "devices")
        prefs.set(deviceNames, forKey: "selectedDeviceNames")
        failedLock = nil
        ble.startMonitor(uuids: selected)
    }

    func monitoringDidChange() {
        discardRecoveredDepartures()
        if settingsPending, pendingLock == nil, !ble.isConfirmingDeparture {
            // Let this BLE callback (and any queued screen saver event) finish first.
            DispatchQueue.main.async { [weak self] in self?.applySettingsIfReady() }
        }
        updateMonitoringActivity()
        refreshSelectedRows()
        let title: String
        var symbol: String?
        var monitoring = false
        var color = NSColor.secondaryLabelColor
        var detailID: UUID?
        var countdownText = ""
        if ble.screenLocked {
            title = t("screen_locked")
            symbol = "lock.fill"
        } else if let pendingLock {
            title = t(pendingLock.waiting ? "waiting_lock" : "locking_screen")
            symbol = "clock"
            color = .systemOrange
            detailID = pendingLock.departures.first?.uuid
        } else if ble.bluetoothState == .unauthorized || ble.bluetoothState == .poweredOff {
            title = t(ble.bluetoothState == .unauthorized ? "bluetooth_denied" : "bluetooth_off")
            color = .systemRed
        } else if ble.monitoredUUIDs.isEmpty {
            title = t("device_not_set")
        } else if ble.suspended {
            title = t("paused")
        } else if ble.bluetoothState != .poweredOn {
            title = t("bluetooth_unavailable")
            color = .systemRed
        } else if let countdown = ble.displayedCountdown {
            let seconds = countdown.seconds
            title = String(format: t(seconds == 1 ? "locking_in_second" : "locking_in_seconds"), seconds)
            symbol = "clock"
            monitoring = true
            color = .systemOrange
            detailID = countdown.uuid
            if (1...5).contains(seconds) { countdownText = String(format: t("countdown"), seconds) }
        } else if let failedLock {
            title = t("lock_not_confirmed")
            color = .systemRed
            detailID = failedLock.departures.first?.uuid
        } else if ble.nearbyUUIDs.isEmpty {
            title = ble.monitoredUUIDs.count == 1 ? t("waiting_for_device")
                : String(format: t("waiting_devices"), ble.monitoredUUIDs.count)
            color = .systemYellow
            if ble.monitoredUUIDs.count == 1 { detailID = ble.monitoredUUIDs.first }
        } else {
            title = ble.monitoredUUIDs.count == 1 ? t("monitoring")
                : String(format: t("monitoring_devices"), ble.nearbyUUIDs.count, ble.monitoredUUIDs.count)
            monitoring = true
            color = .systemGreen
            if ble.monitoredUUIDs.count == 1 { detailID = ble.monitoredUUIDs.first }
        }

        // Refresh the snapshot even when the status title hasn't changed.
        var detail = ""
        if let uuid = detailID {
            detail = shortLabel(name(for: uuid), uuid: uuid)
            if let rssi = ble.statusRSSI(for: uuid) {
                detail += " · " + signalValue(rssi)
            }
        }
        statusHeader.update(title, detail: detail, color: color)
        guard monitorMenuItem.title != title else { return }
        monitorMenuItem.title = title
        let needsPermission = ble.bluetoothState == .unauthorized && !ble.screenLocked && pendingLock == nil
        if needsPermission || monitorMenuItem.view == nil {
            monitorMenuItem.view = needsPermission ? nil : statusHeader
        }
        monitorMenuItem.target = needsPermission ? self : nil
        monitorMenuItem.action = needsPermission ? #selector(openBluetoothPrivacy) : nil
        monitorMenuItem.isEnabled = needsPermission
        monitorMenuItem.toolTip = needsPermission ? t("bluetooth_instructions") : nil
        let button = statusItem.button
        button?.toolTip = title
        button?.setAccessibilityLabel(title)
        button?.attributedTitle = NSAttributedString(string: countdownText, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        ])
        let statusImage = monitoring ? monitoringIcon : waitingIcon
        button?.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: title) } ?? statusImage
        button?.imagePosition = countdownText.isEmpty ? .imageOnly : .imageLeading
    }

    @objc private func openBluetoothPrivacy() {
        guard ble.bluetoothState == .unauthorized else { return }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"),
              NSWorkspace.shared.open(url) else {
            showError("bluetooth_instructions")
            return
        }
    }

    private func loadStatusIcon(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "pdf"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }

    private func shortLabel(_ label: String, uuid: UUID) -> String {
        let shortID = String(uuid.uuidString.prefix(8))
        if label == uuid.uuidString { return shortID }
        if ble.monitoredUUIDs.contains(where: { $0 != uuid && name(for: $0) == label }) {
            return label + " · " + shortID
        }
        return label
    }

    func devicesDidLeave(_ events: [BLE.Departure]) {
        guard !events.isEmpty else { return }
        let departures = events.map { event in
            let name = name(for: event.uuid)
            let trigger = ActivityLog.Lock.Trigger(device: shortLabel(name, uuid: event.uuid),
                                                   reason: event.reason, signal: event.evidence)
            return Departure(uuid: event.uuid, name: name, trigger: trigger)
        }
        requestLock(departures)
    }

    private func requestLock(_ departures: [Departure]) {
        if isScreenLocked() {
            updateScreenState(true)
            return
        }
        // KVO delivery can lag behind an incoming Bluetooth event.
        checkSaverState()
        guard var request = pendingLock else {
            startLock(departures)
            return
        }
        var known = Set(request.departures.map(\.uuid))
        if let queued = request.afterSaverExit { known.formUnion(queued.map(\.uuid)) }
        let additions = departures.filter { known.insert($0.uuid).inserted }
        guard !additions.isEmpty else { return }
        if request.afterSaverExit != nil {
            request.afterSaverExit?.append(contentsOf: additions)
        } else {
            request.departures.append(contentsOf: additions)
        }
        pendingLock = request
    }

    private func startLock(_ departures: [Departure]) {
        failedLock = nil
        pendingLock = LockRequest(departures: departures, usingSaver: prefs.bool(forKey: "screensaver"))
        attemptLock()
    }

    private func discardRecoveredDepartures() {
        if let failed = failedLock, !failed.departures.isEmpty,
           !failed.departures.contains(where: { ble.departedUUIDs.contains($0.uuid) }) {
            failedLock = nil
        }
        guard var request = pendingLock, !request.departures.isEmpty || request.afterSaverExit?.isEmpty == false else { return }
        request.departures.removeAll { !ble.departedUUIDs.contains($0.uuid) }
        request.afterSaverExit?.removeAll { !ble.departedUUIDs.contains($0.uuid) }
        if !ble.isMonitoring || (request.departures.isEmpty && request.afterSaverExit?.isEmpty != false) {
            appLog.notice("Lock cancelled. No active departure remains.")
            clearLockRequest()
        } else {
            pendingLock = request
        }
    }

    private func clearLockRequest() {
        lockCheckTimer?.invalidate()
        lockCheckTimer = nil
        saverObservation?.invalidate()
        saverObservation = nil
        pendingLock = nil
    }

    private var saverRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.lastPathComponent == "ScreenSaverEngine.app" && !$0.isTerminated
        }
    }

    private func checkSaverState() {
        guard let request = pendingLock, request.usingSaver, request.submitted, request.afterSaverExit == nil else { return }
        if saverRunning {
            pendingLock?.sawSaver = true
            return
        }
        guard request.sawSaver else { return } // The saver may still be launching.
        pendingLock?.afterSaverExit = []
        pendingLock?.waiting = true
        appLog.notice("Screen saver exited. Rechecking lock state.")
        scheduleLockCheck(after: min(0.75, request.expiresAt - ProcessInfo.processInfo.systemUptime)) { app in
            guard var pending = app.pendingLock, let queued = pending.afterSaverExit else { return }
            pending.afterSaverExit = nil
            if app.saverRunning {
                pending.departures += queued
                app.pendingLock = pending
                app.waitForLateConfirmation()
            } else if pending.departures.isEmpty && !queued.isEmpty {
                // The original device returned while a later departure was queued.
                app.clearLockRequest()
                app.startLock(queued)
            } else {
                app.finishUnconfirmed(pending)
                if !queued.isEmpty { app.startLock(queued) }
            }
        }
        monitoringDidChange()
    }

    private func attemptLock() {
        guard let request = pendingLock else { return }
        let useSaver = request.usingSaver
        let reason = request.departures.first?.reason.rawValue ?? "manual"
        appLog.notice("Requesting lock. Reason=\(reason) saver=\(useSaver) retry=\(request.retried)")
        // A distributed lock notification can arrive while the system call is in progress.
        pendingLock?.submitted = true
        if useSaver {
            let url = URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")
            guard NSWorkspace.shared.open(url) else {
                pendingLock?.submitted = request.submitted
                appLog.error("Screen saver failed to open")
                lockAttemptFailed()
                return
            }
            guard pendingLock != nil else { return }
            // ScreenSaverEngine is an agent. Workspace termination notifications
            // omit LSUIElement apps, but the observable application list includes them.
            if saverObservation == nil {
                saverObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
                    DispatchQueue.main.async { [weak self] in self?.checkSaverState() }
                }
            }
            checkSaverState()
        } else {
            let result = SACLockScreenImmediate()
            if result != 0 {
                appLog.error("Immediate lock returned code=\(result)")
            }
        }

        guard pendingLock != nil, pendingLock?.afterSaverExit == nil else { return }
        pollForLock(until: ProcessInfo.processInfo.systemUptime + 2)
        monitoringDidChange()
    }

    private func scheduleLockCheck(after delay: TimeInterval, action: @escaping @MainActor @Sendable (AppDelegate) -> Void) {
        lockCheckTimer?.invalidate()
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { [weak self] timer in
            let identifier = ObjectIdentifier(timer)
            MainActor.assumeIsolated {
                guard let self, self.lockCheckTimer.map(ObjectIdentifier.init) == identifier else { return }
                self.lockCheckTimer = nil
                if self.isScreenLocked() {
                    self.updateScreenState(true)
                    return
                }
                self.discardRecoveredDepartures()
                if self.pendingLock != nil { action(self) }
            }
        }
        lockCheckTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pollForLock(until deadline: TimeInterval) {
        scheduleLockCheck(after: 0.25) { app in
            if ProcessInfo.processInfo.systemUptime >= deadline {
                app.lockAttemptFailed()
            } else {
                app.pollForLock(until: deadline)
            }
        }
    }

    private func lockAttemptFailed() {
        discardRecoveredDepartures()
        guard let request = pendingLock else { return }
        guard !request.retried, !request.departures.isEmpty else {
            waitForLateConfirmation()
            return
        }

        appLog.warning("Lock not confirmed. Rechecking in one second.")
        scheduleLockCheck(after: 1) { app in
            app.checkSaverState()
            guard let pending = app.pendingLock, pending.afterSaverExit == nil else { return }
            // A running saver may still be in the system's password grace period.
            // It is not evidence of a lock. Avoid launching it again.
            if pending.usingSaver && pending.sawSaver {
                app.waitForLateConfirmation()
            } else {
                app.pendingLock?.retried = true
                app.attemptLock()
            }
        }
        monitoringDidChange()
    }

    private func waitForLateConfirmation() {
        guard let request = pendingLock else { return }
        let remaining = request.expiresAt - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, request.submitted, !request.departures.isEmpty else {
            finishUnconfirmed(request)
            return
        }
        // Observe the distributed lock notification without continuing to poll.
        pendingLock?.waiting = true
        scheduleLockCheck(after: remaining) { app in
            if let pending = app.pendingLock { app.finishUnconfirmed(pending) }
        }
        monitoringDidChange()
    }

    private func finishUnconfirmed(_ request: LockRequest) {
        appLog.error("Lock not confirmed. No further retries.")
        clearLockRequest()
        failedLock = request
        saveOutcome(request, confirmed: false)
        monitoringDidChange()
    }

    private func saveOutcome(_ request: LockRequest, confirmed: Bool) {
        guard !request.departures.isEmpty else { return }
        ActivityLog.record(.init(date: Date(), confirmed: confirmed, retried: request.retried,
                                 usingSaver: request.usingSaver, triggers: request.departures.map(\.trigger)))
        loadHistory(afterWrite: true)
    }

    private func isScreenLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Int == 1
    }

    private func notifyLock(deviceName: String, reason: DepartureReason) {
        let content = UNMutableNotificationContent()
        content.title = t(reason == .lost ? "notification_lost_signal" : "notification_device_away")
        content.body = String(format: t("notification_locked"), Host.current().localizedName ?? t("mac_name"), deviceName)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "lock", content: content, trigger: nil)) { error in
            if let error {
                appLog.error("Lock notification failed. Code=\((error as NSError).code)")
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    @objc private func screenStateChanged(_ notification: Notification) {
        let locked = isScreenLocked()
        updateScreenState(locked)
        if notification.name == (locked ? Self.screenDidUnlock : Self.screenDidLock) {
            // The session state can lag behind the distributed notification.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.updateScreenState(self.isScreenLocked())
            }
        }
    }

    private func updateScreenState(_ locked: Bool) {
        if locked {
            if var request = pendingLock {
                clearLockRequest()
                request.departures += request.afterSaverExit ?? []
                let confirmed = request.submitted && ProcessInfo.processInfo.systemUptime <= request.expiresAt
                saveOutcome(request, confirmed: confirmed)
                if confirmed, let departure = request.departures.first {
                    appLog.notice("Screen lock confirmed. Retry=\(request.retried)")
                    notifyLock(deviceName: departure.name, reason: departure.reason)
                }
            }
            failedLock = nil
            isDeviceMenuOpen = false
        }
        if ble.screenLocked == locked {
            monitoringDidChange()
        } else {
            ble.setScreenLocked(locked)
        }
    }

    private func updateMonitoringActivity() {
        let process = ProcessInfo.processInfo
        if ble.isMonitoring, activityToken == nil {
            activityToken = process.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "BLE device monitoring requires timely timer firing"
            )
        } else if !ble.isMonitoring, let activityToken {
            process.endActivity(activityToken)
            self.activityToken = nil
        }
    }

    @objc private func onSystemWake(_ notification: Notification) {
        wakeTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: false) { [weak self] timer in
            let id = ObjectIdentifier(timer)
            MainActor.assumeIsolated {
                guard let self, self.wakeTimer.map(ObjectIdentifier.init) == id, !self.isSystemPoweringOff else { return }
                self.wakeTimer = nil
                self.sleeping = false
                NSApp.setActivationPolicy(.accessory)
                self.restoreSession()
            }
        }
        wakeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func restoreSession() {
        guard !sleeping, activeSession, !isSystemPoweringOff else { return }
        ActivityLog.maintain(force: true)
        updateScreenState(isScreenLocked())
        ble.setSuspended(false)
    }

    private func suspendSession() {
        clearLockRequest()
        failedLock = nil
        isDeviceMenuOpen = false
        pairingRefreshTimer?.invalidate()
        pairingRefreshTimer = nil
        ble.setSuspended(true)
    }

    @objc private func onSystemSleep(_ notification: Notification) {
        sleeping = true
        wakeTimer?.invalidate()
        wakeTimer = nil
        NSApp.setActivationPolicy(.regular)
        suspendSession()
    }

    @objc private func sessionChanged(_ notification: Notification) {
        activeSession = notification.name == NSWorkspace.sessionDidBecomeActiveNotification
        if activeSession { restoreSession() } else { suspendSession() }
    }

    private func savedValue(_ option: MonitoringOption) -> Int {
        let value = prefs.integer(forKey: option.rawValue)
        return option.range.contains(value) ? value : option.fallback
    }

    private func saveValue(_ value: Int, for option: MonitoringOption) {
        guard option.range.contains(value), savedValue(option) != value else { return }
        prefs.set(value, forKey: option.rawValue)
        settingsPending = true
        applySettingsIfReady()
    }

    private func applySettingsIfReady() {
        guard settingsPending else { return }
        if pendingLock == nil, !ble.isConfirmingDeparture {
            settingsPending = false
            let threshold = savedValue(.threshold)
            if threshold != ble.lockRSSI { failedLock = nil }
            ble.configure(threshold: threshold, seconds: savedValue(.confirmation))
        }
        updateSettingTitles()
    }

    @objc private func selectOption(_ sender: NSMenuItem) {
        guard let option = sender.representedObject as? MonitoringOption else { return }
        saveValue(sender.tag, for: option)
    }

    @objc private func editOption(_ sender: NSMenuItem) {
        guard let option = sender.representedObject as? MonitoringOption else { return }
        valueEditor.present(option, value: savedValue(option)) { [weak self] value in
            self?.saveValue(value, for: option)
        }
    }

    @objc private func toggleUseScreensaver(_ item: NSMenuItem) {
        let value = !prefs.bool(forKey: "screensaver")
        prefs.set(value, forKey: "screensaver")
        item.state = value ? .on : .off
    }

    private func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        let pending = status == .requiresApproval
        let key = pending ? "login_approval" : (loginError ? "login_failed" : "launch_at_login")
        loginItem?.title = t(key)
        loginItem?.state = pending ? .mixed : (status == .enabled ? .on : .off)
    }

    @objc private func toggleLaunchAtLogin(_ item: NSMenuItem) {
        let service = SMAppService.mainApp
        loginError = false
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            do {
                if service.status == .enabled {
                    try service.unregister()
                } else {
                    try service.register()
                }
            } catch {
                loginError = true
                appLog.error("Login item update failed. Code=\((error as NSError).code)")
            }
        }
        refreshLoginItem()
        if loginError { showError("login_failed") }
    }

    private func showError(_ key: String) {
        let alert = NSAlert()
        alert.messageText = t(key)
        NSApp.activate()
        alert.runModal()
    }

    private func loadHistory(afterWrite: Bool = false) {
        if readingHistory {
            historyDirty = historyDirty || afterWrite
            return
        }
        readingHistory = true
        ActivityLog.history(reusing: afterWrite ? nil : cachedHistory) { [weak self] snapshot in
            guard let self else { return }
            self.readingHistory = false
            if self.historyDirty {
                self.historyDirty = false
                self.loadHistory(afterWrite: true)
                return
            }
            let day = Calendar.current.startOfDay(for: Date())
            if self.historyDay != day || self.cachedHistory?.records != snapshot?.records {
                self.historyDay = day
                self.populateHistory(snapshot?.records)
            }
            self.cachedHistory = snapshot
        }
    }

    private func historyReason(_ reason: DepartureReason) -> String {
        t(reason == .lost ? "history_lost" : "history_away")
    }

    private func populateHistory(_ records: [ActivityLog.Lock]?, loading: Bool = false) {
        historyMenu.removeAllItems()
        defer {
            historyMenu.addItem(.separator())
            historyMenu.addItem(withTitle: t("show_logs"), action: #selector(showLogs), keyEquivalent: "").target = self
        }
        guard let records, let first = records.first?.triggers.first else {
            let key = loading ? "loading_history" : (records == nil ? "history_failed" : "no_history")
            historyMenu.addItem(.sectionHeader(title: t(key)))
            return
        }

        let singleDevice = records.allSatisfy { $0.triggers.count == 1 && $0.triggers.first?.device == first.device }
        if singleDevice {
            historyMenu.addItem(.sectionHeader(title: compactName(first.device)))
            historyMenu.addItem(.separator())
        }
        let calendar = Calendar.current
        let times = records.map { $0.date.formatted(date: .omitted, time: .shortened) }
        let digits = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular)
        let style = NSMutableParagraphStyle()
        let width = times.map { ($0 as NSString).size(withAttributes: [.font: digits]).width }.max() ?? 0
        style.tabStops = [NSTextTab(textAlignment: .left, location: ceil(width) + 16)]
        var previousDay: Date?
        for (record, clock) in zip(records, times) {
            let date = calendar.startOfDay(for: record.date)
            if date != previousDay {
                let label = calendar.isDateInToday(date) ? t("today") : calendar.isDateInYesterday(date)
                    ? t("yesterday") : date.formatted(date: .abbreviated, time: .omitted)
                historyMenu.addItem(.sectionHeader(title: label))
                previousDay = date
            }
            let reasons = Set(record.triggers.map(\.reason))
            let summary = [DepartureReason.away, .lost].filter(reasons.contains).map(historyReason)
            var parts = [summary.joined(separator: " / ")]
            if !singleDevice { parts.append(compactName(record.triggers.map(\.device).joined(separator: ", "))) }
            if !record.confirmed {
                parts.append(t("history_unconfirmed"))
            } else if record.retried {
                parts.append(t("retried"))
            }
            let title = clock + "\t" + parts.joined(separator: " · ")
            let text = NSMutableAttributedString(string: title, attributes: [.paragraphStyle: style, .font: NSFont.menuFont(ofSize: 0)])
            text.addAttribute(.font, value: digits, range: NSRange(location: 0, length: clock.utf16.count))
            if !record.confirmed {
                let range = (title as NSString).range(of: t("history_unconfirmed"), options: .backwards)
                text.addAttribute(.foregroundColor, value: NSColor.systemRed, range: range)
            }
            let item = historyMenu.addItem(withTitle: title, action: #selector(showHistoryDetail(_:)), keyEquivalent: "")
            item.target = self
            item.attributedTitle = text
            item.representedObject = record
        }
    }

    private func compactName(_ name: String) -> String {
        name.count > 30 ? String(name.prefix(26)) + "…" : name
    }

    private func historyDetail(_ record: ActivityLog.Lock, available: NSSize) -> NSView {
        let grid = NSGridView()
        grid.columnSpacing = 26
        grid.rowSpacing = 6
        grid.rowAlignment = .firstBaseline
        let width = max(1, available.width - 44)
        func line(_ title: String, _ value: String, warning: Bool = false) {
            let label = NSTextField(labelWithString: title)
            label.textColor = .secondaryLabelColor
            let field = NSTextField(labelWithString: value)
            field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            field.alignment = .right
            field.isSelectable = true
            if warning { field.textColor = .systemRed }
            grid.addRow(with: [label, field])
        }
        line(t("result_time"), record.date.formatted(date: .abbreviated, time: .standard))
        line(t("result"), t(record.confirmed ? "confirmed" : "history_unconfirmed"), warning: !record.confirmed)
        line(t("retry"), t(record.retried ? "yes" : "no"))
        line(t("lock_method"), t(record.usingSaver ? "screen_saver" : "direct_lock"))
        for trigger in record.triggers {
            let heading = NSTextField(labelWithString: trigger.device)
            heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            heading.lineBreakMode = .byTruncatingMiddle
            heading.toolTip = trigger.device
            heading.widthAnchor.constraint(lessThanOrEqualToConstant: min(width, 460)).isActive = true
            let row = grid.addRow(with: [heading, NSGridCell.emptyContentView])
            row.mergeCells(in: NSRange(location: 0, length: 2))
            row.topPadding = 10
            line(t("reason"), historyReason(trigger.reason))
            guard let signal = trigger.signal else { continue }
            line(t("last_rssi"), signalValue(signal.lastRSSI))
            line(t("smoothed_rssi"), signalValue(signal.smoothedRSSI))
            line(t("reading_age"), String(format: t("duration"), locale: Locale.current, signal.secondsSinceReading))
            line(t("reading_source"), t(signal.connectedRead ? "connected_read" : "advertisement"))
            line(t("lock_rssi"), signalValue(signal.threshold))
            line(t("departure_confirmation_time"), String(format: t("seconds"), signal.confirmationSeconds))
            line(t("elapsed"), String(format: t("duration"), locale: Locale.current, signal.elapsed))
            line(t("missed_samples"), String(signal.failedSamples))
        }
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 1).xPlacement = .trailing
        let size = grid.fittingSize
        grid.frame = NSRect(x: 20, y: 16, width: min(width, max(340, ceil(size.width))), height: ceil(size.height))
        let content = NSView(frame: NSRect(origin: .zero, size: NSSize(width: grid.frame.width + 40, height: grid.frame.height + 32)))
        content.addSubview(grid)
        guard content.frame.height > available.height else { return content }

        // Only very long multi-device events need a scroll container.
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: content.frame.width + bar, height: available.height))
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = content
        scroll.contentView.scroll(to: NSPoint(x: 0, y: content.frame.height - scroll.contentSize.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        return scroll
    }

    @objc private func showHistoryDetail(_ sender: NSMenuItem) {
        guard let record = sender.representedObject as? ActivityLog.Lock,
              let screen = statusItem.button?.window?.screen ?? NSScreen.main else { return }
        let panel = historyWindow ?? NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = t("lock_history")
        let bounds = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let content = historyDetail(record, available: panel.contentRect(forFrameRect: bounds).size)
        panel.setContentSize(content.frame.size)
        panel.contentView = content
        if !panel.isVisible {
            panel.setFrameOrigin(NSPoint(x: bounds.midX - panel.frame.width / 2, y: bounds.midY - panel.frame.height / 2))
        }
        panel.setFrame(panel.constrainFrameRect(panel.frame, to: screen), display: true)
        historyWindow = panel
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func showLogs() {
        if !NSWorkspace.shared.open(ActivityLog.directory) { showError("history_failed") }
    }

    #if DEBUG
    @objc private func testLock() {
        requestLock([])
    }
    #endif

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isQuittingValidated || isSystemPoweringOff {
            return .terminateNow
        }

        guard !authenticatingQuit else { return .terminateLater }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSystemPoweringOff else { return }
                self.showError("quit_auth_unavailable")
            }
            return .terminateCancel
        }
        authenticatingQuit = true
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: t("auth_to_quit")) { success, evaluateError in
            DispatchQueue.main.async {
                guard self.authenticatingQuit else { return }
                self.authenticatingQuit = false
                if success {
                    self.isQuittingValidated = true
                } else if let error = evaluateError as NSError?, error.code != LAError.userCancel.rawValue {
                    let alert = NSAlert(error: error)
                    NSApp.activate()
                    alert.runModal()
                }
                NSApplication.shared.reply(toApplicationShouldTerminate: success)
            }
        }
        return .terminateLater
    }

    @objc private func onSystemPowerOff(_ notification: Notification) {
        isSystemPoweringOff = true
        wakeTimer?.invalidate()
        clearLockRequest()
        if authenticatingQuit {
            authenticatingQuit = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    private func updateSettingTitles() {
        let threshold = signalValue(ble.lockRSSI)
        let seconds = MonitoringOption.confirmation.formatted(Int(ble.confirmationTime))
        lockRSSIItem.toolTip = savedValue(.threshold) != ble.lockRSSI ? t("apply_next_round") : nil
        confirmationItem.toolTip = savedValue(.confirmation) != Int(ble.confirmationTime) ? t("apply_next_round") : nil
        let items = [(lockRSSIItem, t("lock_rssi"), threshold), (confirmationItem, t("departure_confirmation_time"), seconds)]
        let font = NSFont.menuFont(ofSize: 0)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
        let labelWidth = items.map { ($0.1 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let valueWidth = items.map { ($0.2 as NSString).size(withAttributes: [.font: digits]).width }.max() ?? 0
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: max(154, ceil(labelWidth + valueWidth) + 20))]
        for (item, label, value) in items {
            let title = NSMutableAttributedString(string: label + "\t", attributes: [.font: font, .paragraphStyle: style])
            title.append(NSAttributedString(string: value, attributes: [.font: digits, .paragraphStyle: style]))
            item.attributedTitle = title
        }
    }

    private func addOptions(to menu: NSMenu, for option: MonitoringOption) {
        menu.delegate = self
        for value in option.presets {
            let item = menu.addItem(withTitle: option.formatted(value), action: #selector(selectOption(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option
            item.tag = value
        }
        menu.addItem(.separator())
        let custom = menu.addItem(withTitle: t("custom"), action: #selector(editOption(_:)), keyEquivalent: "")
        custom.target = self
        custom.representedObject = option
    }

    private func updateOptions(_ menu: NSMenu, for option: MonitoringOption) {
        let value = savedValue(option)
        let custom = !option.presets.contains(value)
        for item in menu.items where !item.isSeparatorItem {
            if item.action == #selector(editOption(_:)) {
                item.title = custom ? t("custom") + "   " + option.formatted(value) : t("custom")
                item.state = custom ? .on : .off
            } else {
                item.state = item.tag == value ? .on : .off
            }
        }
    }

    private func constructMenu() {
        mainMenu.delegate = self
        mainMenu.addItem(monitorMenuItem)
        mainMenu.addItem(.separator())

        mainMenu.addItem(withTitle: t("device"), action: nil, keyEquivalent: "").submenu = deviceMenu
        deviceMenu.delegate = self
        deviceMenu.autoenablesItems = false

        lockRSSIItem.title = t("lock_rssi")
        lockRSSIItem.submenu = lockRSSIMenu
        mainMenu.addItem(lockRSSIItem)
        addOptions(to: lockRSSIMenu, for: .threshold)

        confirmationItem.title = t("departure_confirmation_time")
        confirmationItem.submenu = confirmationMenu
        mainMenu.addItem(confirmationItem)
        addOptions(to: confirmationMenu, for: .confirmation)
        mainMenu.addItem(.separator())

        let screensaver = mainMenu.addItem(withTitle: t("use_screensaver_to_lock"), action: #selector(toggleUseScreensaver(_:)), keyEquivalent: "")
        screensaver.target = self
        screensaver.state = prefs.bool(forKey: "screensaver") ? .on : .off

        loginItem = mainMenu.addItem(withTitle: t("launch_at_login"), action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        loginItem?.target = self
        refreshLoginItem()

        mainMenu.addItem(.separator())
        mainMenu.addItem(withTitle: t("lock_history"), action: nil, keyEquivalent: "").submenu = historyMenu
        historyMenu.delegate = self
        populateHistory(nil, loading: true)
        loadHistory()

        #if DEBUG
        mainMenu.addItem(.separator())
        mainMenu.addItem(withTitle: t("test_lock"), action: #selector(testLock), keyEquivalent: "").target = self
        #endif

        mainMenu.addItem(.separator())
        mainMenu.addItem(withTitle: t("quit"), action: #selector(quitApp), keyEquivalent: "q").target = self
        statusItem.menu = mainMenu
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(sessionChanged(_:)), name: event, object: nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        ActivityLog.flush()
    }

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        ActivityLog.maintain(force: true)
        NSApp.setActivationPolicy(.accessory)
        constructMenu()
        ble.configure(threshold: savedValue(.threshold), seconds: savedValue(.confirmation))

        let savedDevices = prefs.stringArray(forKey: "devices") ?? []
        let selected = Set(savedDevices.compactMap(UUID.init(uuidString:)))
        let savedNames = prefs.dictionary(forKey: "selectedDeviceNames") as? [String: String] ?? [:]
        deviceNames = savedNames.filter { key, _ in UUID(uuidString: key).map(selected.contains) == true }
        ble.setSuspended(!activeSession)
        ble.setScreenLocked(isScreenLocked())
        ble.delegate = self
        ble.startMonitor(uuids: selected)
        appLog.notice("Preferences restored. Selected=\(selected.count) threshold=\(self.ble.lockRSSI) confirmation=\(self.ble.confirmationTime)s")

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(onSystemPowerOff(_:)), name: NSWorkspace.willPowerOffNotification, object: nil)
        workspace.addObserver(self, selector: #selector(onSystemSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(onSystemWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenStateChanged(_:)), name: NSWorkspace.screensDidWakeNotification, object: nil)
        if let distributed = DistributedNotificationCenter.default as? DistributedNotificationCenter {
            for event in [Self.screenDidLock, Self.screenDidUnlock] {
                distributed.addObserver(self, selector: #selector(screenStateChanged(_:)),
                                        name: event, object: nil, suspensionBehavior: .deliverImmediately)
            }
        }

        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, error in
            if let error {
                appLog.error("Notification authorization failed. Code=\((error as NSError).code)")
            }
        }
    }
}

@_silgen_name("SACLockScreenImmediate")
func SACLockScreenImmediate() -> Int32
