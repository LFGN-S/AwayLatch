import Cocoa
import LocalAuthentication
import Quartz
import ServiceManagement
import UserNotifications

private let appLog = ActivityLog(category: "Application")

func t(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate, BLEDelegate {
    private struct Departure {
        let uuid: UUID
        let name: String
        let reason: DepartureReason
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
    private static let confirmationOptions = [10, 60, 120, 180, 300]
    private static let confirmationKey = "departureConfirmationTime"
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let ble = BLE()
    private let mainMenu = NSMenu()
    private let deviceMenu = NSMenu()
    private let lockRSSIMenu = NSMenu()
    private let confirmationMenu = NSMenu()
    private let historyMenu = NSMenu()
    private var historyRequest: UUID?
    private var loginItem: NSMenuItem?
    private var loginError = false
    private let prefs = UserDefaults.standard
    private lazy var monitoringIcon = loadStatusIcon("StatusBarConnected")
    private lazy var waitingIcon = loadStatusIcon("StatusBarDisconnected")
    private lazy var showAllButton = NSButton(checkboxWithTitle: t("show_all_nearby_devices"),
                                              target: self, action: #selector(toggleShowAllNearbyDevices(_:)))
    private lazy var showAllItem: NSMenuItem = {
        let button = showAllButton
        button.font = .menuFont(ofSize: 0)
        let size = button.fittingSize
        let height = max(24, size.height + 4)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 28, height: height))
        button.frame = NSRect(x: 12, y: (height - size.height) / 2, width: size.width, height: size.height)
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
    private var monitorMenuItem: NSMenuItem?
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
            migratePreferences(.standard, from: "com.shawnrain.BLELock", to: bundleIdentifier)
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
            refreshLoginItem()
            ActivityLog.maintain()
        } else if menu === deviceMenu {
            if !isDeviceMenuOpen {
                rebuildDeviceMenu()
            }
        } else if menu === historyMenu {
            loadHistory()
        } else {
            let selectedTag: Int
            if menu === lockRSSIMenu {
                selectedTag = ble.lockRSSI
            } else if menu === confirmationMenu {
                selectedTag = Int(ble.confirmationTime)
            } else {
                return
            }
            for item in menu.items {
                item.state = item.tag == selectedTag ? .on : .off
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === deviceMenu {
            isDeviceMenuOpen = true
            ble.startScanning()
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === historyMenu {
            historyRequest = nil
        } else if menu === deviceMenu {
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
            let device = LEDeviceInfo(name: name(for: uuid), rssi: ble.monitoredRSSI[uuid], connected: connectedIDs.contains(uuid))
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

    private func deviceTitle(_ name: String, info: LEDeviceInfo, selected: UUID? = nil) -> String {
        var parts = [name]
        let waiting = ble.isMonitoring && selected.map { !ble.nearbyUUIDs.contains($0) } == true
        if let rssi = info.rssi {
            parts.append(String(format: t("signal_value"), rssi))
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
                || (info.rssi == nil) != (ble.monitoredRSSI[uuid] == nil)
        }
        guard !changed.isEmpty else { return }
        displayedReady = ble.nearbyUUIDs
        let connected = Set(ble.connectedPeripherals().map(\.identifier))
        for uuid in changed {
            guard let old = listedDevices[uuid] else { continue }
            listedDevices[uuid] = LEDeviceInfo(name: old.name, rssi: ble.monitoredRSSI[uuid],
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
        let reading = isSelected && ble.isMonitoring ? ble.monitoredRSSI[device.uuid] : device.rssi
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
        updateMonitoringActivity()
        refreshSelectedRows()
        let title: String
        let symbol: String?
        let monitoring: Bool
        if ble.screenLocked {
            title = t("screen_locked")
            symbol = "lock.fill"
            monitoring = false
        } else if pendingLock != nil {
            title = t(pendingLock?.waiting == true ? "waiting_lock" : "locking_screen")
            symbol = "clock"
            monitoring = false
        } else if ble.centralMgr.state == .unauthorized || ble.centralMgr.state == .poweredOff {
            title = t(ble.centralMgr.state == .unauthorized ? "bluetooth_denied" : "bluetooth_off")
            symbol = nil
            monitoring = false
        } else if ble.monitoredUUIDs.isEmpty {
            title = t("device_not_set")
            symbol = nil
            monitoring = false
        } else if ble.suspended {
            title = t("paused")
            symbol = nil
            monitoring = false
        } else if ble.centralMgr.state != .poweredOn {
            title = t("bluetooth_unavailable")
            symbol = nil
            monitoring = false
        } else if ble.lockRSSI == ble.LOCK_DISABLED {
            title = t("automatic_lock_disabled")
            symbol = nil
            monitoring = false
        } else if let seconds = ble.displayedSecondsUntilLock {
            title = String(format: t(seconds == 1 ? "locking_in_second" : "locking_in_seconds"), seconds)
            symbol = "clock"
            monitoring = true
        } else if failedLock != nil {
            title = t("lock_not_confirmed")
            symbol = nil
            monitoring = false
        } else if ble.nearbyUUIDs.isEmpty {
            title = t("waiting_for_device")
            symbol = nil
            monitoring = false
        } else {
            title = ble.monitoredUUIDs.count == 1 ? t("monitoring")
                : String(format: t("monitoring_devices"), ble.nearbyUUIDs.count, ble.monitoredUUIDs.count)
            symbol = nil
            monitoring = true
        }

        guard monitorMenuItem?.title != title else { return }
        monitorMenuItem?.title = title
        let needsPermission = ble.centralMgr.state == .unauthorized && !ble.screenLocked && pendingLock == nil
        monitorMenuItem?.target = needsPermission ? self : nil
        monitorMenuItem?.action = needsPermission ? #selector(openBluetoothPrivacy) : nil
        monitorMenuItem?.isEnabled = needsPermission
        monitorMenuItem?.toolTip = needsPermission ? t("bluetooth_instructions") : nil
        let button = statusItem.button
        button?.toolTip = title
        let statusImage = monitoring ? monitoringIcon : waitingIcon
        button?.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: title) } ?? statusImage
    }

    @objc private func openBluetoothPrivacy() {
        guard ble.centralMgr.state == .unauthorized else { return }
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

    func deviceDidLeave(_ uuid: UUID, reason: DepartureReason) {
        requestLock(Departure(uuid: uuid, name: name(for: uuid), reason: reason))
    }

    private func requestLock(_ departure: Departure? = nil) {
        if isScreenLocked() {
            updateScreenState(true)
            return
        }
        // KVO delivery can lag behind an incoming Bluetooth event.
        checkSaverState()
        guard var request = pendingLock else {
            startLock(departure.map { [$0] } ?? [])
            return
        }
        guard let departure, !request.departures.contains(where: { $0.uuid == departure.uuid }),
              request.afterSaverExit?.contains(where: { $0.uuid == departure.uuid }) != true else { return }
        if request.afterSaverExit != nil {
            request.afterSaverExit?.append(departure)
        } else {
            request.departures.append(departure)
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
        guard let departure = request.departures.first else { return }
        let labels = request.departures.map {
            $0.name == $0.uuid.uuidString ? String($0.uuid.uuidString.prefix(8)) : $0.name
        }
        let mixed = request.departures.contains { $0.reason != departure.reason }
        ActivityLog.record(.init(date: Date(), device: labels.joined(separator: ", "),
                                 reason: mixed ? "mixed" : departure.reason.rawValue, confirmed: confirmed, retried: request.retried))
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

    @objc private func setLockRSSI(_ item: NSMenuItem) {
        prefs.set(item.tag, forKey: "lockRSSI")
        failedLock = nil
        ble.lockRSSI = item.tag
    }

    @objc private func setConfirmationTime(_ item: NSMenuItem) {
        prefs.set(item.tag, forKey: Self.confirmationKey)
        ble.confirmationTime = Double(item.tag)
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
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func loadHistory() {
        let request = UUID()
        historyRequest = request
        let rows = historyMenu.items.dropFirst(2)
        rows.first?.title = t("loading_history")
        for item in rows.dropFirst() { item.isHidden = true }
        ActivityLog.history { [weak self] records in
            guard self?.historyRequest == request else { return }
            guard let records, !records.isEmpty else {
                rows.first?.title = t(records == nil ? "history_failed" : "no_history")
                return
            }
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate("Mdjmm")
            for (item, record) in zip(rows, records) {
                let reason: String
                switch record.reason {
                case "mixed": reason = [t("history_away"), t("history_lost")].joined(separator: " / ")
                case "lost": reason = t("history_lost")
                default: reason = t("history_away")
                }
                var parts = [formatter.string(from: record.date), record.device, reason]
                if !record.confirmed { parts.append(t("history_unconfirmed")) }
                if record.retried { parts.append(t("retried")) }
                item.title = parts.joined(separator: " · ")
                item.isHidden = false
            }
        }
    }

    @objc private func showLogs() {
        if !NSWorkspace.shared.open(ActivityLog.directory) { showError("history_failed") }
    }

    #if DEBUG
    @objc private func testLock() {
        requestLock()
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
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .terminateNow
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
                    NSApp.activate(ignoringOtherApps: true)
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

    private func addConfirmationOptions() {
        for seconds in Self.confirmationOptions {
            let label = seconds == 10 ? t("continuous_10s") : String(format: t("seconds"), seconds)
            let item = confirmationMenu.addItem(withTitle: label, action: #selector(setConfirmationTime(_:)), keyEquivalent: "")
            item.target = self
            item.tag = seconds
        }
        confirmationMenu.delegate = self
    }

    private func constructMenu() {
        mainMenu.delegate = self
        monitorMenuItem = mainMenu.addItem(withTitle: "", action: nil, keyEquivalent: "")

        mainMenu.addItem(withTitle: t("device"), action: nil, keyEquivalent: "").submenu = deviceMenu
        deviceMenu.delegate = self
        deviceMenu.autoenablesItems = false

        mainMenu.addItem(withTitle: t("lock_rssi"), action: nil, keyEquivalent: "").submenu = lockRSSIMenu
        lockRSSIMenu.delegate = self
        for rssi in BLE.thresholds {
            let item = lockRSSIMenu.addItem(withTitle: String(format: t("signal_value"), rssi), action: #selector(setLockRSSI(_:)), keyEquivalent: "")
            item.target = self
            item.tag = rssi
        }
        lockRSSIMenu.addItem(.separator())
        let disabled = lockRSSIMenu.addItem(withTitle: t("disabled"), action: #selector(setLockRSSI(_:)), keyEquivalent: "")
        disabled.target = self
        disabled.tag = ble.LOCK_DISABLED

        mainMenu.addItem(withTitle: t("departure_confirmation_time"), action: nil, keyEquivalent: "").submenu = confirmationMenu
        addConfirmationOptions()

        let screensaver = mainMenu.addItem(withTitle: t("use_screensaver_to_lock"), action: #selector(toggleUseScreensaver(_:)), keyEquivalent: "")
        screensaver.target = self
        screensaver.state = prefs.bool(forKey: "screensaver") ? .on : .off

        loginItem = mainMenu.addItem(withTitle: t("launch_at_login"), action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        loginItem?.target = self
        refreshLoginItem()

        mainMenu.addItem(withTitle: t("lock_history"), action: nil, keyEquivalent: "").submenu = historyMenu
        historyMenu.delegate = self
        historyMenu.addItem(withTitle: t("show_logs"), action: #selector(showLogs), keyEquivalent: "").target = self
        historyMenu.addItem(.separator())
        for index in 0..<ActivityLog.historyLimit {
            let item = historyMenu.addItem(withTitle: t("loading_history"), action: nil, keyEquivalent: "")
            item.isHidden = index > 0
        }

        #if DEBUG
        mainMenu.addItem(.separator())
        mainMenu.addItem(withTitle: t("test_lock"), action: #selector(testLock), keyEquivalent: "").target = self
        #endif

        mainMenu.addItem(.separator())
        mainMenu.addItem(withTitle: t("quit"), action: #selector(quitApp), keyEquivalent: "q").target = self
        statusItem.menu = mainMenu
    }

    private static func migratePreferences(_ prefs: UserDefaults, from oldDomain: String, to newDomain: String) {
        let migrated = "didMigrateBLELockPreferences"
        let current = prefs.persistentDomain(forName: newDomain) ?? [:]
        guard current[migrated] as? Bool != true else { return }

        var previous = prefs.persistentDomain(forName: oldDomain) ?? [:]
        if previous["devices"] == nil, let device = previous["device"] as? String {
            previous["devices"] = [device]
        }
        previous[confirmationKey] = previous[confirmationKey] ?? previous["lockDelay"]
        let keys = ["devices", "selectedDeviceNames", "lockRSSI", confirmationKey,
                    "screensaver", "showAllNearbyDevices"]
        for key in keys where current[key] == nil {
            if let value = previous[key] {
                prefs.set(value, forKey: key)
            }
        }
        // Preserve a legacy opt-in once. Later changes belong to System Settings.
        if current["launchAtLogin"] == nil, previous["launchAtLogin"] as? Bool == true,
           SMAppService.mainApp.status == .notRegistered {
            do { try SMAppService.mainApp.register() }
            catch { appLog.error("Could not migrate login item. Code=\((error as NSError).code)") }
        }
        prefs.set(true, forKey: migrated)
    }

    private func restoreMonitoringPreferences() {
        let lockRSSI = prefs.integer(forKey: "lockRSSI")
        if lockRSSI == ble.LOCK_DISABLED {
            ble.lockRSSI = lockRSSI
        } else if lockRSSI != 0 {
            let clamped = min(-60, max(-80, lockRSSI))
            ble.lockRSSI = BLE.thresholds.min { abs($0 - clamped) < abs($1 - clamped) } ?? -70
            if ble.lockRSSI != lockRSSI { prefs.set(ble.lockRSSI, forKey: "lockRSSI") }
        }
        let saved = prefs.integer(forKey: Self.confirmationKey)
        let bounded = min(300, max(10, saved))
        ble.confirmationTime = Double(Self.confirmationOptions.min { abs($0 - bounded) < abs($1 - bounded) } ?? 10)
        if saved != 0, saved != Int(ble.confirmationTime) {
            prefs.set(Int(ble.confirmationTime), forKey: Self.confirmationKey)
        }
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
        restoreMonitoringPreferences()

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
