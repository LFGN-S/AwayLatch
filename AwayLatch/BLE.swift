import Foundation
@preconcurrency import CoreBluetooth

private let bleLog = ActivityLog(category: "Bluetooth")

private let DeviceInformation = CBUUID(string: "180A")
private let connectedServices = [DeviceInformation, CBUUID(string: "180F"), CBUUID(string: "1812")]
private let ManufacturerName = CBUUID(string: "2A29")
private let ModelName = CBUUID(string: "2A24")
private let ExposureNotification = CBUUID(string: "FD6F")

@MainActor
final class Device {
    let uuid: UUID
    var peripheral: CBPeripheral?
    var manufacturer: String?
    var model: String?
    var advData: Data?
    var rssi: Int = 0
    fileprivate var lastSeenAt: TimeInterval = 0
    var localName: String?

    var displayName: String {
        for name in [peripheral?.name, localName].compactMap({ $0 }) {
            if !name.isEmpty, name != "iPhone", name != "iPad" { return name }
        }
        if let manufacturer {
            guard let model else { return manufacturer }
            if manufacturer == "Apple Inc.", let name = appleDeviceNames[model] { return name }
            return manufacturer + "/" + model
        }
        if let name = peripheral?.name, !name.isEmpty { return name }
        if let model { return model }
        // The stable identity must not contain a changing distance estimate.
        if let adv = advData, adv.count >= 25, adv.starts(with: [0x4c, 0, 2, 0x15]) {
            let data = adv.dropFirst(20)
            let major = Int(data[data.startIndex]) << 8 | Int(data[data.startIndex + 1])
            let minor = Int(data[data.startIndex + 2]) << 8 | Int(data[data.startIndex + 3])
            return String(format: t("ibeacon_name"), major, minor)
        }
        return uuid.description
    }

    init(uuid _uuid: UUID) {
        uuid = _uuid
    }
}

enum DepartureReason: String, Codable, Sendable {
    case lost, away
}

/// Frozen at the BLE decision, before signal expiry or a delayed system lock.
struct DepartureEvidence: Codable, Sendable, Equatable {
    let lastRSSI: Int
    let smoothedRSSI: Int
    let secondsSinceReading: TimeInterval
    let connectedRead: Bool
    let threshold: Int
    let confirmationSeconds: Int
    let elapsed: TimeInterval
    let failedSamples: Int
}

@MainActor
protocol BLEDelegate: AnyObject {
    func deviceDiscovered(_ device: Device)
    func connectionDidChange(_ uuid: UUID)
    func monitoringDidChange()
    func devicesDidLeave(_ departures: [BLE.Departure])
}

@MainActor
final class BLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    struct Departure {
        let uuid: UUID
        let reason: DepartureReason
        let evidence: DepartureEvidence
    }

    private enum ScanPhase: Equatable {
        case continuous
        case sampling(startedAt: TimeInterval, window: TimeInterval)
        case waiting(window: TimeInterval)
    }

    private static let sampledRounds = 3

    private struct AdvertisementTiming {
        private var gaps: [(second: TimeInterval, longest: TimeInterval)] = []
        private var previousGap: TimeInterval?

        mutating func record(gap: TimeInterval, at time: TimeInterval) {
            // One long absence is not a new broadcast cadence. Allow consistently slow devices.
            defer { previousGap = gap }
            if gap > 2 * window(at: time) {
                guard let previousGap, gap >= previousGap / 2, gap <= 2 * previousGap else { return }
            }
            let second = floor(time)
            if let index = gaps.indices.last, gaps[index].second == second {
                gaps[index].longest = max(gaps[index].longest, gap)
            } else {
                gaps.removeAll { $0.second < second - 60 }
                gaps.append((second, gap))
            }
        }

        func window(at time: TimeInterval) -> TimeInterval {
            let longestGap = gaps.lazy.filter { $0.second >= time - 61 }.map(\.longest).max() ?? 0
            return max(2, 2 * longestGap)
        }

        func isCalibrated(at time: TimeInterval) -> Bool {
            gaps.count >= 5 && gaps[gaps.count - 5].second >= time - 61
        }
    }

    private struct Confirmation {
        let startedAt: TimeInterval
        let window: TimeInterval
        var failedSamples = 0
    }

    private struct Signal {
        let time: TimeInterval
        let raw: Int
        let smoothed: Int
        let connectedRead: Bool
    }

    struct Countdown: Equatable {
        let uuid: UUID
        let seconds: Int
    }

    // Share the confirmation timer. A missing accessory can reconnect to macOS
    // without advertising, well before the next 30-second watchdog tick.
    private struct ConnectionRecovery {
        var nextCheck: TimeInterval
        var checksLeft = 6
        var earlyAttempts = 0
    }

    private enum ConnectionPolicy: Equatable {
        case eligible
        case advertisementsOnly
        case coolingDown(until: TimeInterval)
    }

    /// One lifetime per monitored device. An RSSI change resets measurements
    /// without throwing away a healthy connection.
    @MainActor private final class Target {
        var peripheral: CBPeripheral?
        var policy = ConnectionPolicy.eligible
        var connectionTimer: Timer?
        var readTimer: Timer?
        var lastAttempt: TimeInterval?
        var lastRead: TimeInterval?
        var recovery: ConnectionRecovery?
        var timing = AdvertisementTiming()
        var confirmation: Confirmation?
        var signal: Signal?
        var visibleRSSI: Int?
        var samples: [Int] = []

        func resetMeasurements() {
            recovery = nil
            timing = AdvertisementTiming()
            confirmation = nil
            signal = nil
            visibleRSSI = nil
            samples.removeAll()
        }

        func smooth(_ rssi: Int) -> Int {
            if samples.count == 5 { samples.removeFirst() }
            samples.append(rssi)
            // Floor preserves comparisons for e.g. −70.8 < −70.
            return Int(floor(Double(samples.reduce(0, +)) / Double(samples.count)))
        }
    }

    static let thresholds = [-60, -65, -70, -75, -80]
    static let thresholdRange = -100 ... -45
    static let defaultThreshold = -70
    static let confirmationOptions = [10, 60, 120, 180, 300]
    static let confirmationRange = 10...1200
    static let defaultConfirmation = 10
    private static let activeInterval = 2.0
    private static let connectInterval = 6.0
    private let discoveryLifetime = 60.0
    private var centralMgr: CBCentralManager!
    var bluetoothState: CBManagerState { centralMgr.state }
    private(set) var devices: [UUID: Device] = [:]
    private var discoveryExpiryTimer: Timer?
    weak var delegate: BLEDelegate?
    private var scanMode = false
    private(set) var monitoredUUIDs: Set<UUID> = []
    private(set) var nearbyUUIDs: Set<UUID> = []
    private(set) var departedUUIDs: Set<UUID> = []
    private(set) var suspended = false
    private(set) var screenLocked = false
    private(set) var isMonitoring = false
    private(set) var lockRSSI = BLE.defaultThreshold
    private(set) var confirmationTime = Double(BLE.defaultConfirmation)
    var isConfirmingDeparture: Bool { targets.values.contains { $0.confirmation != nil } }

    func configure(threshold: Int, seconds: Int) {
        guard Self.thresholdRange.contains(threshold), Self.confirmationRange.contains(seconds),
              !isConfirmingDeparture else { return }
        let timeChanged = confirmationTime != Double(seconds)
        confirmationTime = Double(seconds)
        if threshold != lockRSSI {
            lockRSSI = threshold
            nearbyUUIDs.removeAll()
            departedUUIDs.removeAll()
            for target in targets.values { target.resetMeasurements() }
            clearSampling()
            refreshMonitoring()
        } else if timeChanged, isMonitoring {
            resumeContinuousScanning()
        }
    }

    private(set) var displayedCountdown: Countdown?

    private var targets: [UUID: Target] = [:]
    private var confirmationTimer: Timer?
    private var nextConfirmationCheck: TimeInterval?
    private var watchdogTimer: Timer?
    private var scanPhase = ScanPhase.continuous
    private var scanPhaseTimer: Timer?
    private var scanStartedAt: TimeInterval?
    private var qualifiedInWindow: Set<UUID> = []

    private var canScan: Bool {
        !suspended && !screenLocked && centralMgr.state == .poweredOn
    }

    private var shouldScan: Bool {
        guard canScan else { return false }
        if scanMode { return true }
        if case .waiting = scanPhase { return false }
        return isMonitoring && targets.values.contains { $0.lastRead == nil }
    }

    private var advertisementTargets: Set<UUID> {
        monitoredUUIDs.filter { targets[$0]?.lastRead == nil }
    }

    private func monitorAdvertisements(uuid: UUID, retryAfter: TimeInterval? = nil) {
        guard let target = targets[uuid] else { return }
        let switched = target.policy == .eligible
        if let retryAfter {
            let now = ProcessInfo.processInfo.systemUptime
            if switched { target.policy = .coolingDown(until: now + retryAfter) }
            if target.readTimer != nil { beginRecovery(for: target, at: now) }
        } else {
            target.policy = .advertisementsOnly
            target.recovery = nil
        }
        guard switched else { return }
        let active = target.readTimer
        active?.invalidate()
        target.readTimer = nil
        target.connectionTimer?.invalidate()
        target.connectionTimer = nil
        target.lastRead = nil
        if active != nil {
            target.samples.removeAll()
            if scanMode { delegate?.connectionDidChange(uuid) }
        }
        if target.lastAttempt != nil, let peripheral = target.peripheral {
            cancelConnectionIfNeeded(peripheral)
        }
        resumeContinuousScanning()
    }

    private func cancelConnectionIfNeeded(_ peripheral: CBPeripheral) {
        guard centralMgr.state == .poweredOn,
              peripheral.state == .connecting || peripheral.state == .connected else { return }
        centralMgr.cancelPeripheralConnection(peripheral)
    }

    private func updateScanning() {
        guard centralMgr.state == .poweredOn else {
            scanStartedAt = nil
            return
        }
        guard shouldScan else {
            if centralMgr.isScanning { centralMgr.stopScan() }
            scanStartedAt = nil
            return
        }
        guard !centralMgr.isScanning else { return }
        centralMgr.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        scanStartedAt = ProcessInfo.processInfo.systemUptime
    }

    private func shouldAvoidConnecting(_ peripheral: CBPeripheral, localName: String?, manufacturer: Data?) -> Bool {
        if let mfgData = manufacturer, mfgData.count >= 2 {
            let b0 = mfgData[mfgData.startIndex]
            let b1 = mfgData[mfgData.startIndex + 1]
            // Apple company identifier: 0x004C (little-endian in advertisement payload)
            if (b0 == 0x4c && b1 == 0x00) || (b0 == 0x00 && b1 == 0x4c) {
                return true
            }
        }
        for name in [peripheral.name, localName].compactMap({ $0 }) {
            let normalized = name.lowercased()
            if ["iphone", "ipad", "apple watch", "airpods"].contains(where: normalized.contains) {
                return true
            }
        }
        return false
    }

    func startScanning() {
        scanMode = true
        resumeContinuousScanning()
    }

    func knownName(for uuid: UUID) -> String? {
        devices[uuid]?.displayName ?? targets[uuid]?.peripheral?.name
    }

    func statusRSSI(for uuid: UUID) -> Int? {
        targets[uuid]?.visibleRSSI
    }

    // Connected BLE accessories (notably HID mice) may stop advertising. This query
    // doesn't claim the system connection or supply a signal measurement.
    func connectedPeripherals() -> [CBPeripheral] {
        guard canScan else { return [] }
        return centralMgr.retrieveConnectedPeripherals(withServices: connectedServices)
    }

    private func beginRecovery(for target: Target, at now: TimeInterval) {
        guard target.recovery == nil, target.policy != .advertisementsOnly else { return }
        target.recovery = ConnectionRecovery(nextCheck: now)
    }

    private func recoverConnectedTargets(_ candidates: Set<UUID>, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let missing = candidates.filter { uuid in
            guard let target = targets[uuid], target.readTimer == nil, target.connectionTimer == nil,
                  target.policy != .advertisementsOnly,
                  now >= (target.lastAttempt ?? -.infinity) + Self.connectInterval else { return false }
            if case let .coolingDown(until) = target.policy, now < until,
               (target.recovery?.earlyAttempts ?? 0) >= 2 { return false }
            guard let last = target.signal?.time else { return true }
            if target.confirmation != nil || target.recovery != nil { return true }
            // A scheduled gap between advertisement windows is not a signal loss.
            return scanPhase == .continuous && now >= last + windowLength(for: target, at: last)
        }
        guard !missing.isEmpty else { return }
        for p in connectedPeripherals() where missing.contains(p.identifier) {
            let uuid = p.identifier
            guard p.state == .disconnected, let target = targets[uuid] else { continue }
            if shouldAvoidConnecting(p, localName: devices[uuid]?.localName, manufacturer: devices[uuid]?.advData) {
                monitorAdvertisements(uuid: uuid)
                continue
            }
            if case let .coolingDown(until) = target.policy, now < until {
                beginRecovery(for: target, at: now)
                target.recovery?.earlyAttempts += 1
            }
            target.peripheral = p
            target.policy = .eligible
            connectMonitoredPeripheral(uuid: uuid)
        }
    }

    func stopScanning() {
        scanMode = false
        updateScanning()
        checkConfirmations()
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value { scanMode = false }
        refreshMonitoring()
    }

    func setScreenLocked(_ value: Bool) {
        guard screenLocked != value else { return }
        screenLocked = value
        if value { scanMode = false }
        refreshMonitoring()
    }

    func startMonitor(uuids: Set<UUID>) {
        let removed = monitoredUUIDs.subtracting(uuids)
        monitoredUUIDs = uuids
        for uuid in removed {
            resetMonitoring(for: uuid)
        }
        refreshMonitoring(restartScan: true)
    }

    private func refreshMonitoring(restartScan: Bool = false) {
        let shouldMonitor = canScan && !monitoredUUIDs.isEmpty
        if isMonitoring != shouldMonitor {
            isMonitoring = shouldMonitor
            bleLog.notice("Monitoring enabled=\(shouldMonitor) devices=\(self.monitoredUUIDs.count) locked=\(self.screenLocked) suspended=\(self.suspended)")
            if shouldMonitor {
                startWatchdog()
            } else {
                clearSampling()
                scheduleConfirmationCheck(at: nil)
                displayedCountdown = nil
                watchdogTimer?.invalidate()
                watchdogTimer = nil
                for uuid in monitoredUUIDs {
                    resetMonitoring(for: uuid)
                }
            }
        }
        if !canScan {
            discoveryExpiryTimer?.invalidate()
            discoveryExpiryTimer = nil
            devices.removeAll()
        }
        if isMonitoring {
            for uuid in monitoredUUIDs where targets[uuid] == nil { targets[uuid] = Target() }
            recoverConnectedTargets(advertisementTargets)
        }
        if restartScan, isMonitoring {
            resumeContinuousScanning()
        } else {
            updateScanning()
        }
        checkConfirmations()
        delegate?.monitoringDidChange()
    }

    private func resetMonitoring(for uuid: UUID) {
        nearbyUUIDs.remove(uuid)
        departedUUIDs.remove(uuid)
        guard let target = targets.removeValue(forKey: uuid) else { return }
        target.readTimer?.invalidate()
        target.connectionTimer?.invalidate()
        if let peripheral = target.peripheral, target.policy == .eligible, target.lastAttempt != nil {
            cancelConnectionIfNeeded(peripheral)
        }
    }

    private func clearSampling() {
        scanPhaseTimer?.invalidate()
        scanPhaseTimer = nil
        scanPhase = .continuous
        qualifiedInWindow.removeAll()
    }

    private func resumeContinuousScanning() {
        let previousPhase = scanPhase
        clearSampling()
        updateScanning()
        if case .sampling = previousPhase, centralMgr.isScanning {
            // The uninterrupted confirmation starts when we leave the sampled phase.
            scanStartedAt = ProcessInfo.processInfo.systemUptime
        }
        if previousPhase != .continuous {
            clearAdvertisementSamples()
            let pending = targets.values.filter { $0.confirmation != nil }.count
            bleLog.notice("Continuous scan resumed. Discovery=\(self.scanMode) pending=\(pending)")
        }
        // Re-evaluate after the current Bluetooth callback finishes processing its reading.
        scheduleConfirmationCheck(at: ProcessInfo.processInfo.systemUptime)
    }

    private func clearAdvertisementSamples() {
        for target in targets.values where target.lastRead == nil { target.samples.removeAll() }
    }

    private func windowLength(for target: Target, at time: TimeInterval) -> TimeInterval {
        target.lastRead == nil ? target.timing.window(at: time) : 2 * Self.activeInterval + 0.5
    }

    private var samplingInterval: TimeInterval {
        confirmationTime / Double(Self.sampledRounds + 1)
    }

    private func considerSampling(at now: TimeInterval) {
        guard confirmationTime > Double(Self.defaultConfirmation), !scanMode, scanPhase == .continuous,
              let scanStartedAt, now - scanStartedAt >= 15, !nearbyUUIDs.isEmpty,
              !isConfirmingDeparture else { return }
        let broadcasting = advertisementTargets
        guard !broadcasting.isEmpty else { return }
        // Unarmed selections share the window, but never accrue misses.
        var window = 2.0
        for uuid in nearbyUUIDs {
            guard let target = targets[uuid], let rssi = target.visibleRSSI, rssi >= lockRSSI else { return }
            guard broadcasting.contains(uuid) else { continue }
            guard target.policy != .eligible, target.timing.isCalibrated(at: now) else { return }
            window = max(window, windowLength(for: target, at: now))
        }
        // The last two segments must fit the third sample and two windows of continuous listening.
        guard samplingInterval - window >= 2, 3 * window <= 2 * samplingInterval else { return }

        bleLog.notice("Sampling started. Window=\(window)s interval=\(self.samplingInterval)s")
        startSample(at: now, window: window)
    }

    private func startSample(at now: TimeInterval, window: TimeInterval) {
        scanPhase = .sampling(startedAt: now, window: window)
        qualifiedInWindow.removeAll()
        clearAdvertisementSamples()
        updateScanning()
        scheduleScanPhase(at: now + window)
    }

    private func scheduleScanPhase(at time: TimeInterval) {
        scanPhaseTimer?.invalidate()
        let delay = max(0, time - ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceScanPhase(at: ProcessInfo.processInfo.systemUptime)
                self?.checkConfirmations()
            }
        }
        scanPhaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func advanceScanPhase(at now: TimeInterval) {
        switch scanPhase {
        case .continuous:
            return
        case let .sampling(startedAt, window):
            guard centralMgr.isScanning else {
                restartInterruptedScan()
                return
            }
            let unconfirmed = advertisementTargets.intersection(nearbyUUIDs).subtracting(qualifiedInWindow)
            if !unconfirmed.isEmpty, now < startedAt + window {
                scheduleScanPhase(at: startedAt + window)
                return
            }
            var expired = false
            var continuous = now >= startedAt + samplingInterval
            for uuid in unconfirmed {
                guard let target = targets[uuid] else { continue }
                var confirmation = target.confirmation ?? Confirmation(startedAt: startedAt, window: window)
                confirmation.failedSamples += 1
                target.confirmation = confirmation
                if confirmation.failedSamples >= Self.sampledRounds { continuous = true }
                // Keep the last evidence for the lock record while invalidating both menu snapshots.
                if target.samples.isEmpty, target.visibleRSSI != nil {
                    target.visibleRSSI = nil
                    expired = true
                }
                bleLog.notice("Sample missed. Device=\(uuid.logID) round=\(confirmation.failedSamples) window=\(window)s")
            }
            if continuous {
                resumeContinuousScanning()
            } else {
                scanPhase = .waiting(window: window)
                updateScanning()
                scheduleScanPhase(at: startedAt + samplingInterval)
            }
            if expired { delegate?.monitoringDidChange() }
        case let .waiting(window):
            startSample(at: now, window: window)
        }
    }

    private func scheduleConfirmationCheck(at time: TimeInterval?) {
        guard isMonitoring, let time else {
            confirmationTimer?.invalidate()
            confirmationTimer = nil
            nextConfirmationCheck = nil
            return
        }
        if let nextConfirmationCheck, nextConfirmationCheck <= time { return }
        confirmationTimer?.invalidate()
        nextConfirmationCheck = time
        let delay = max(0, time - ProcessInfo.processInfo.systemUptime)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.confirmationTimer = nil
                self?.nextConfirmationCheck = nil
                self?.checkConfirmations()
            }
        }
        confirmationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            bleLog.notice("Bluetooth state=\(central.state.rawValue)")
            refreshMonitoring()
        }
    }

    private func recordDepartures(_ batch: [Departure]) {
        guard !batch.isEmpty, isMonitoring, canScan else { return }
        // Delivery can immediately lock the screen and reset all devices.
        // Finish the whole round before making a single delegate call.
        for event in batch {
            let uuid = event.uuid
            guard let target = targets[uuid] else { continue }
            target.confirmation = nil
            target.timing = AdvertisementTiming()
            if event.reason == .lost {
                target.signal = nil
                target.visibleRSSI = nil
                target.samples.removeAll()
            }
            nearbyUUIDs.remove(uuid)
            departedUUIDs.insert(uuid)
        }
        if scanPhase != .continuous { resumeContinuousScanning() }
        delegate?.devicesDidLeave(batch)
    }

    private func listeningSince(_ lastSignal: TimeInterval, for target: Target) -> TimeInterval? {
        if target.lastRead != nil { return lastSignal }
        guard scanPhase == .continuous, centralMgr.isScanning, let scanStartedAt else { return nil }
        // Preserve evidence collected on the link before switching to advertisements.
        if let confirmation = target.confirmation, confirmation.failedSamples == 0,
           confirmation.startedAt < scanStartedAt { return lastSignal }
        return max(lastSignal, scanStartedAt)
    }

    private func checkConfirmations(at now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                                    statusChanged: Bool = false) {
        guard isMonitoring, canScan else {
            scheduleConfirmationCheck(at: nil)
            return
        }
        var nextCheck: TimeInterval?
        var countdown: Countdown?
        var earliestDeadline = TimeInterval.infinity
        var readingExpired = false
        var departures: [Departure] = []
        func checkAgain(at time: TimeInterval) {
            nextCheck = min(nextCheck ?? time, time)
        }

        for (uuid, target) in targets {
            guard let signal = target.signal else { continue }
            let lastSignal = signal.time
            guard nearbyUUIDs.contains(uuid) else {
                if now >= lastSignal + discoveryLifetime {
                    target.signal = nil
                    if target.visibleRSSI != nil { readingExpired = true }
                    target.visibleRSSI = nil
                    target.samples.removeAll()
                } else {
                    checkAgain(at: lastSignal + discoveryLifetime)
                }
                continue
            }
            let deadline: TimeInterval
            let silent: Bool
            if let confirmation = target.confirmation, confirmation.failedSamples > 0 {
                beginRecovery(for: target, at: now)
                guard let continuousSince = listeningSince(confirmation.startedAt, for: target) else { continue }
                silent = now >= max(lastSignal, continuousSince) + confirmation.window
                // Weak packets do not reset a sampled departure. A qualifying reading clears it.
                deadline = max(confirmation.startedAt + confirmationTime, continuousSince + 2 * confirmation.window)
            } else {
                guard let listening = listeningSince(lastSignal, for: target) else { continue }
                let window = target.confirmation?.window ?? windowLength(for: target, at: lastSignal)
                let silenceAt = listening + window
                silent = now >= silenceAt
                if silent, target.confirmation == nil {
                    bleLog.notice("Signal missing. Device=\(uuid.logID) window=\(window)s")
                    target.confirmation = Confirmation(startedAt: silenceAt, window: window)
                }
                guard let confirmation = target.confirmation,
                      let continuousSince = listeningSince(confirmation.startedAt, for: target) else {
                    checkAgain(at: silenceAt)
                    continue
                }
                // A weak packet following silence is still negative evidence, not a new wait.
                let evidenceAt = silent ? min(listening, continuousSince) + 2 * window
                    : continuousSince + min(window, confirmationTime)
                deadline = max(confirmation.startedAt + confirmationTime, evidenceAt)
                if !silent, now < deadline { checkAgain(at: silenceAt) }
            }
            if silent, target.visibleRSSI != nil {
                target.visibleRSSI = nil
                readingExpired = true
            }
            guard let confirmation = target.confirmation else { continue }
            if now >= deadline {
                let elapsed = now - confirmation.startedAt
                bleLog.notice("Departure confirmed. Device=\(uuid.logID) silent=\(silent) elapsed=\(elapsed)s")
                departures.append(Departure(uuid: uuid, reason: silent ? .lost : .away, evidence: DepartureEvidence(
                    lastRSSI: signal.raw, smoothedRSSI: signal.smoothed,
                    secondsSinceReading: now - lastSignal, connectedRead: signal.connectedRead,
                    threshold: lockRSSI, confirmationSeconds: Int(confirmationTime),
                    elapsed: elapsed, failedSamples: confirmation.failedSamples
                )))
            } else {
                if target.lastRead == nil { beginRecovery(for: target, at: now) }
                // Delay only the UI. Every device keeps its original evidence and deadline.
                let showAt = confirmation.startedAt + (confirmationTime == Double(Self.defaultConfirmation) ? 2 : 5)
                if now >= showAt {
                    if deadline < earliestDeadline {
                        earliestDeadline = deadline
                        countdown = Countdown(uuid: uuid, seconds: Int(ceil(deadline - now)))
                    }
                    checkAgain(at: min(deadline, now + 1))
                } else {
                    checkAgain(at: min(deadline, showAt))
                }
            }
        }

        var due = Set<UUID>()
        for (uuid, target) in targets {
            guard var recovery = target.recovery, recovery.checksLeft > 0, recovery.earlyAttempts < 2,
                  target.readTimer == nil, target.connectionTimer == nil else { continue }
            if now >= recovery.nextCheck {
                due.insert(uuid)
                recovery.checksLeft -= 1
                recovery.nextCheck = now + Self.activeInterval
                target.recovery = recovery
            }
            if recovery.checksLeft > 0 { checkAgain(at: recovery.nextCheck) }
        }
        if !due.isEmpty { recoverConnectedTargets(due, at: now) }
        let countdownChanged = displayedCountdown != countdown
        displayedCountdown = countdown
        scheduleConfirmationCheck(at: nextCheck)
        recordDepartures(departures)
        if statusChanged || readingExpired || countdownChanged || !departures.isEmpty {
            delegate?.monitoringDidChange()
        }
    }

    private func updateMonitoredPeripheral(uuid: UUID, rssi: Int) {
        guard isMonitoring, let target = targets[uuid] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let previousSignal = target.signal?.time
        let qualifies = rssi >= lockRSSI
        let becameNearby = qualifies && nearbyUUIDs.insert(uuid).inserted
        let recovered = qualifies && target.confirmation != nil
        let sampling = if case .sampling = scanPhase { target.lastRead == nil } else { false }
        if becameNearby {
            target.samples.removeAll()
            bleLog.notice("Device confirmed nearby. Device=\(uuid.logID)")
            if scanPhase != .continuous { resumeContinuousScanning() }
        } else if recovered || (sampling && qualifies && !qualifiedInWindow.contains(uuid)) {
            // Start a fresh average with the reading that ended this device's absence.
            target.samples.removeAll()
        } else if let previousSignal, now - previousSignal >= 2 * windowLength(for: target, at: previousSignal) {
            // Don't average a new weak packet with strong packets from before a long absence.
            target.samples.removeAll()
        }

        let estimatedRSSI = target.smooth(rssi)
        target.signal = Signal(time: now, raw: rssi, smoothed: estimatedRSSI, connectedRead: target.lastRead != nil)
        let firstReading = target.visibleRSSI == nil
        target.visibleRSSI = estimatedRSSI
        if qualifies { departedUUIDs.remove(uuid) }
        // Time spent waiting for the first packet is not an advertising interval.
        if !becameNearby, scanPhase == .continuous, target.policy != .eligible, qualifies,
           let scanStartedAt, let previousSignal, previousSignal >= scanStartedAt {
            target.timing.record(gap: now - previousSignal, at: now)
        }
        if qualifies {
            target.recovery = nil
            if let cancelled = target.confirmation {
                target.confirmation = nil
                bleLog.notice("Signal recovered. Device=\(uuid.logID) elapsed=\(now - cancelled.startedAt)s")
            }
            if sampling, !becameNearby, qualifiedInWindow.insert(uuid).inserted,
               advertisementTargets.isSubset(of: qualifiedInWindow) {
                advanceScanPhase(at: now)
            }
        } else if !sampling, nearbyUUIDs.contains(uuid), target.confirmation == nil, estimatedRSSI < lockRSSI {
            let confirmation = Confirmation(startedAt: now, window: windowLength(for: target, at: now))
            bleLog.notice("Weak signal. Device=\(uuid.logID) window=\(confirmation.window)s")
            target.confirmation = confirmation
        }
        checkConfirmations(at: now, statusChanged: becameNearby || recovered || firstReading)
        considerSampling(at: now)
    }

    private func recordDiscovery(_ device: Device, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        device.lastSeenAt = now
        if discoveryExpiryTimer == nil {
            scheduleDiscoveryExpiry(after: discoveryLifetime)
        }
    }

    private func scheduleDiscoveryExpiry(after delay: TimeInterval) {
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pruneDiscoveries()
            }
        }
        timer.tolerance = 1
        discoveryExpiryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pruneDiscoveries(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        discoveryExpiryTimer?.invalidate()
        discoveryExpiryTimer = nil
        let expiredBefore = now - discoveryLifetime
        devices = devices.filter { $0.value.lastSeenAt > expiredBefore }
        if let oldest = devices.values.lazy.map(\.lastSeenAt).min() {
            scheduleDiscoveryExpiry(after: oldest - expiredBefore)
        }
    }

    private func connectMonitoredPeripheral(uuid: UUID) {
        guard isMonitoring, let target = targets[uuid], target.policy == .eligible,
              let peripheral = target.peripheral, peripheral.state == .disconnected,
              centralMgr.state == .poweredOn else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = target.lastAttempt, now < last + Self.connectInterval { return }
        target.lastAttempt = now
        bleLog.debug("Connecting device=\(uuid.logID)")
        centralMgr.connect(peripheral, options: nil)
        target.connectionTimer?.invalidate()
        let timer = Timer(timeInterval: 60, repeats: false) { [weak self] timer in
            let id = ObjectIdentifier(timer)
            MainActor.assumeIsolated {
                guard let self, let target = self.targets[uuid], target.connectionTimer.map(ObjectIdentifier.init) == id else { return }
                target.connectionTimer = nil
                guard target.peripheral?.state == .connecting else { return }
                bleLog.warning("Connection timeout. Device=\(uuid.logID)")
                self.monitorAdvertisements(uuid: uuid, retryAfter: 300)
            }
        }
        target.connectionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - CBCentralManagerDelegate

    nonisolated func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber)
    {
        guard RSSI.intValue != 127 else { return }
        let uuid = peripheral.identifier
        let (discover, monitor) = MainActor.assumeIsolated { (scanMode, isMonitoring && targets[uuid] != nil) }
        guard discover || monitor else { return }
        let connectable = monitor ? advertisementData[CBAdvertisementDataIsConnectable] as? Bool : nil
        let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let excluded = discover && (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.contains(ExposureNotification) == true
        MainActor.assumeIsolated {
            guard shouldScan else { return }
            let rssi = min(RSSI.intValue, 0)
            if monitor, let target = targets[uuid] {
                target.peripheral = peripheral
                // One non-connectable packet must not cancel a working connection.
                if target.readTimer == nil {
                    if shouldAvoidConnecting(peripheral, localName: localName, manufacturer: manufacturer) {
                        monitorAdvertisements(uuid: uuid)
                    } else if connectable == false {
                        if target.connectionTimer == nil { monitorAdvertisements(uuid: uuid, retryAfter: 8) }
                    } else if case let .coolingDown(until) = target.policy,
                              until <= ProcessInfo.processInfo.systemUptime {
                        target.policy = .eligible
                        resumeContinuousScanning()
                    }
                }
                if target.lastRead == nil { updateMonitoredPeripheral(uuid: uuid, rssi: rssi) }
                if connectable != false, target.readTimer == nil, target.policy == .eligible {
                    connectMonitoredPeripheral(uuid: uuid)
                }
            }
            guard scanMode, !excluded else { return }
            let device: Device
            if let known = devices[uuid] {
                device = known
            } else {
                device = Device(uuid: uuid)
                devices[uuid] = device
            }
            device.peripheral = peripheral
            device.rssi = rssi
            device.advData = manufacturer
            if let localName {
                device.localName = localName
            }
            recordDiscovery(device)
            delegate?.deviceDiscovered(device)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                        didConnect peripheral: CBPeripheral)
    {
        MainActor.assumeIsolated {
            let uuid = peripheral.identifier
            guard isMonitoring, let target = targets[uuid], target.peripheral === peripheral,
                  target.policy == .eligible else {
                cancelConnectionIfNeeded(peripheral)
                return
            }
            peripheral.delegate = self
            if scanMode {
                peripheral.discoverServices([DeviceInformation])
            }
            target.connectionTimer?.invalidate()
            target.connectionTimer = nil
            peripheral.readRSSI()
            startActiveReads(uuid)
            if scanMode { delegate?.connectionDidChange(uuid) }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?)
    {
        MainActor.assumeIsolated {
            guard isMonitoring, targets[peripheral.identifier]?.peripheral === peripheral else { return }
            bleLog.warning("Connection failed. Device=\(peripheral.identifier.logID) code=\((error as NSError?)?.code ?? 0)")
            monitorAdvertisements(uuid: peripheral.identifier, retryAfter: 300)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?)
    {
        MainActor.assumeIsolated {
            guard isMonitoring, targets[peripheral.identifier]?.peripheral === peripheral else { return }
            monitorAdvertisements(uuid: peripheral.identifier, retryAfter: error == nil ? 8 : 300)
        }
    }

    // MARK: - CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        MainActor.assumeIsolated {
            let uuid = peripheral.identifier
            guard isMonitoring, let target = targets[uuid], target.peripheral === peripheral,
                  target.policy == .eligible,
                  error == nil, RSSI.intValue != 127 else { return }
            let firstActiveRead = target.lastRead == nil
            target.lastRead = ProcessInfo.processInfo.systemUptime
            updateMonitoredPeripheral(uuid: uuid, rssi: min(RSSI.intValue, 0))
            if firstActiveRead {
                updateScanning()
            }
        }
    }

    private func startActiveReads(_ uuid: UUID) {
        guard let target = targets[uuid] else { return }
        target.readTimer?.invalidate()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: Self.activeInterval, repeats: true) { [weak self] timer in
            let id = ObjectIdentifier(timer)
            MainActor.assumeIsolated {
                guard let self, let target = self.targets[uuid], target.readTimer.map(ObjectIdentifier.init) == id,
                      let peripheral = target.peripheral else { return }
                let lastRead = target.lastRead ?? startedAt
                let readTimeout = min(10, self.confirmationTime / 2)
                if ProcessInfo.processInfo.systemUptime > lastRead + readTimeout {
                    bleLog.warning("RSSI reads timed out. Resuming advertisement monitoring.")
                    self.monitorAdvertisements(uuid: uuid, retryAfter: 300)
                } else if peripheral.state == .connected {
                    peripheral.readRSSI()
                }
            }
        }
        target.readTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            for service in peripheral.services ?? [] where service.uuid == DeviceInformation {
                peripheral.discoverCharacteristics([ManufacturerName, ModelName], for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?)
    {
        MainActor.assumeIsolated {
            for field in service.characteristics ?? [] where field.uuid == ManufacturerName || field.uuid == ModelName {
                peripheral.readValue(for: field)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?)
    {
        MainActor.assumeIsolated {
            let uuid = peripheral.identifier
            guard monitoredUUIDs.contains(uuid), let device = devices[uuid],
                  let value = characteristic.value, let name = String(data: value, encoding: .utf8) else { return }
            switch characteristic.uuid {
            case ManufacturerName:
                device.manufacturer = name
            case ModelName:
                device.model = name
            default:
                return
            }
            delegate?.deviceDiscovered(device)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                    didModifyServices invalidatedServices: [CBService])
    {
        MainActor.assumeIsolated {
            guard scanMode, devices[peripheral.identifier] != nil else { return }
            peripheral.discoverServices([DeviceInformation])
        }
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.watchdogCheck()
            }
        }
        timer.tolerance = 3
        watchdogTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func watchdogCheck() {
        guard isMonitoring, canScan else { return }
        ActivityLog.maintain()
        recoverConnectedTargets(advertisementTargets)
        guard shouldScan, !centralMgr.isScanning else { return }
        bleLog.warning("Watchdog restarting interrupted scan")
        restartInterruptedScan()
    }

    private func restartInterruptedScan() {
        let wasConfirming = isConfirmingDeparture
        for uuid in advertisementTargets {
            targets[uuid]?.confirmation = nil
        }
        scanStartedAt = nil
        resumeContinuousScanning()
        if wasConfirming && !isConfirmingDeparture { delegate?.monitoringDidChange() }
    }

    override init() {
        super.init()
        centralMgr = CBCentralManager(delegate: self, queue: nil)
    }
}
