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
    var manufacture: String?
    var model: String?
    var advData: Data?
    var rssi: Int = 0
    fileprivate var lastSeenAt: TimeInterval = 0
    var localName: String?

    var displayName: String {
        for name in [peripheral?.name, localName].compactMap({ $0 }) {
            if !name.isEmpty, name != "iPhone", name != "iPad" { return name }
        }
        if let manu = manufacture {
            if let mod = model {
                if manu == "Apple Inc.", let name = appleDeviceNames[mod] { return name }
                return String(format: "%@/%@", manu, mod)
            } else {
                return manu
            }
        }
        if let name = peripheral?.name, name.count > 0 {
            return name
        }
        if let mod = model {
            return mod
        }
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
    let reason: DepartureReason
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
    func deviceDidLeave(_ uuid: UUID, evidence: DepartureEvidence)
}

@MainActor
class BLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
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

    let LOCK_DISABLED = -100
    static let thresholds = [-60, -65, -70, -75, -80]
    private static let activeInterval = 2.0
    private static let connectInterval = 6.0
    private let discoveryLifetime = 60.0
    var centralMgr: CBCentralManager!
    private(set) var devices: [UUID: Device] = [:]
    private var discoveryExpiryTimer: Timer?
    weak var delegate: BLEDelegate?
    private var scanMode = false
    private(set) var monitoredUUIDs: Set<UUID> = []
    private(set) var nearbyUUIDs: Set<UUID> = []
    // A qualifying return also cancels a pending retry.
    private(set) var departedUUIDs: Set<UUID> = []
    private(set) var monitoredRSSI: [UUID: Int] = [:]
    private(set) var suspended = false
    private(set) var screenLocked = false
    private(set) var isMonitoring = false
    var lockRSSI = -70 {
        didSet {
            guard lockRSSI != oldValue else { return }
            nearbyUUIDs.removeAll()
            departedUUIDs.removeAll()
            monitoredRSSI.removeAll()
            latestRSSIs.removeAll()
            lastSignals.removeAll()
            confirmations.removeAll()
            recoveries.removeAll()
            advertisementTimings.removeAll()
            clearSampling()
            refreshMonitoring()
        }
    }
    var confirmationTime = 10.0 {
        didSet {
            if confirmationTime != oldValue {
                resumeContinuousScanning()
            }
        }
    }
    private(set) var displayedCountdown: Countdown?

    private var monitoredPeripherals: [UUID: CBPeripheral] = [:]
    private var lastSignals: [UUID: Signal] = [:]
    private var confirmations: [UUID: Confirmation] = [:]
    private var confirmationTimer: Timer?
    private var nextConfirmationCheck: TimeInterval?
    private var latestRSSIs: [UUID: [Int]] = [:]
    private let latestN = 5
    private var activeModeTimers: [UUID: Timer] = [:]
    private var connectionTimers: [UUID: Timer] = [:]
    private var lastReadAtMap: [UUID: Double] = [:]
    private var noConnectUUIDs: Set<UUID> = []
    private var lastConnectAttemptAt: [UUID: Double] = [:]
    private var connectCooldownUntil: [UUID: Double] = [:]
    private var recoveries: [UUID: ConnectionRecovery] = [:]
    private var watchdogTimer: Timer?
    private var scanPhase = ScanPhase.continuous
    private var scanPhaseTimer: Timer?
    private var scanStartedAt: TimeInterval?
    private var qualifiedInWindow: Set<UUID> = []
    private var advertisementTimings: [UUID: AdvertisementTiming] = [:]

    private var canScan: Bool {
        !suspended && !screenLocked && centralMgr.state == .poweredOn
    }

    private var shouldScan: Bool {
        if case .waiting = scanPhase { return canScan && scanMode }
        return canScan && (scanMode || (isMonitoring && !advertisementTargets.isEmpty))
    }

    private var advertisementTargets: Set<UUID> {
        monitoredUUIDs.filter { lastReadAtMap[$0] == nil }
    }

    private func monitorAdvertisements(uuid: UUID, retryAfter: TimeInterval? = nil) {
        let switched = noConnectUUIDs.insert(uuid).inserted
        if switched || retryAfter == nil {
            connectCooldownUntil[uuid] = retryAfter.map { ProcessInfo.processInfo.systemUptime + $0 }
        }
        if retryAfter == nil {
            recoveries.removeValue(forKey: uuid)
        } else if activeModeTimers[uuid] != nil {
            beginRecovery(for: uuid, at: ProcessInfo.processInfo.systemUptime)
        }
        guard switched else { return }
        let active = activeModeTimers.removeValue(forKey: uuid)
        active?.invalidate()
        connectionTimers.removeValue(forKey: uuid)?.invalidate()
        lastReadAtMap.removeValue(forKey: uuid)
        if active != nil {
            latestRSSIs.removeValue(forKey: uuid)
            if scanMode { delegate?.connectionDidChange(uuid) }
        }
        if lastConnectAttemptAt[uuid] != nil, let peripheral = monitoredPeripherals[uuid] {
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
        devices[uuid]?.displayName ?? monitoredPeripherals[uuid]?.name
    }

    func statusRSSI(for uuid: UUID) -> Int? {
        // Scheduled gaps keep the snapshot. A missed window invalidates a
        // reading from before that window, even before continuous listening resumes.
        guard let signal = lastSignals[uuid] else { return nil }
        if let confirmation = confirmations[uuid], confirmation.failedSamples > 0,
           signal.time < confirmation.startedAt { return nil }
        return monitoredRSSI[uuid]
    }

    // Connected BLE accessories (notably HID mice) may stop advertising. This query
    // doesn't claim the system connection or supply a signal measurement.
    func connectedPeripherals() -> [CBPeripheral] {
        guard canScan else { return [] }
        return centralMgr.retrieveConnectedPeripherals(withServices: connectedServices)
    }

    private func beginRecovery(for uuid: UUID, at now: TimeInterval) {
        guard recoveries[uuid] == nil,
              !noConnectUUIDs.contains(uuid) || connectCooldownUntil[uuid] != nil else { return }
        recoveries[uuid] = ConnectionRecovery(nextCheck: now)
    }

    private func recoverConnectedTargets(_ candidates: Set<UUID>, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let missing = candidates.filter { uuid in
            guard monitoredUUIDs.contains(uuid), activeModeTimers[uuid] == nil, connectionTimers[uuid] == nil,
                  now >= (lastConnectAttemptAt[uuid] ?? -.infinity) + Self.connectInterval else { return false }
            if noConnectUUIDs.contains(uuid) {
                // An absent expiry means this peripheral must only be monitored by advertisement.
                guard let until = connectCooldownUntil[uuid],
                      now >= until || (recoveries[uuid]?.earlyAttempts ?? 0) < 2 else { return false }
            }
            guard let last = lastSignals[uuid]?.time else { return true }
            if confirmations[uuid] != nil || recoveries[uuid] != nil { return true }
            // A scheduled gap between advertisement windows is not a signal loss.
            return scanPhase == .continuous && now >= last + windowLength(for: uuid, at: last)
        }
        guard !missing.isEmpty else { return }
        for p in connectedPeripherals() where missing.contains(p.identifier) {
            let uuid = p.identifier
            guard p.state == .disconnected else { continue }
            if shouldAvoidConnecting(p, localName: devices[uuid]?.localName, manufacturer: devices[uuid]?.advData) {
                monitorAdvertisements(uuid: uuid)
                continue
            }
            if let until = connectCooldownUntil[uuid], now < until {
                beginRecovery(for: uuid, at: now)
                recoveries[uuid]?.earlyAttempts += 1
            }
            monitoredPeripherals[uuid] = p
            noConnectUUIDs.remove(uuid)
            connectCooldownUntil.removeValue(forKey: uuid)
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
        let shouldMonitor = canScan && lockRSSI != LOCK_DISABLED && !monitoredUUIDs.isEmpty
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
        if isMonitoring { recoverConnectedTargets(advertisementTargets) }
        if restartScan, isMonitoring {
            resumeContinuousScanning()
        } else {
            updateScanning()
        }
        checkConfirmations()
        delegate?.monitoringDidChange()
    }

    private func resetMonitoring(for uuid: UUID) {
        confirmations.removeValue(forKey: uuid)
        lastSignals.removeValue(forKey: uuid)
        activeModeTimers.removeValue(forKey: uuid)?.invalidate()
        connectionTimers.removeValue(forKey: uuid)?.invalidate()
        if let peripheral = monitoredPeripherals.removeValue(forKey: uuid),
           !noConnectUUIDs.contains(uuid), lastConnectAttemptAt[uuid] != nil {
            cancelConnectionIfNeeded(peripheral)
        }
        nearbyUUIDs.remove(uuid)
        departedUUIDs.remove(uuid)
        monitoredRSSI.removeValue(forKey: uuid)
        latestRSSIs.removeValue(forKey: uuid)
        lastReadAtMap.removeValue(forKey: uuid)
        advertisementTimings.removeValue(forKey: uuid)
        noConnectUUIDs.remove(uuid)
        lastConnectAttemptAt.removeValue(forKey: uuid)
        connectCooldownUntil.removeValue(forKey: uuid)
        recoveries.removeValue(forKey: uuid)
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
            for uuid in advertisementTargets {
                latestRSSIs.removeValue(forKey: uuid)
            }
            bleLog.notice("Continuous scan resumed. Discovery=\(self.scanMode) pending=\(self.confirmations.count)")
        }
        // Re-evaluate after the current Bluetooth callback finishes processing its reading.
        scheduleConfirmationCheck(at: ProcessInfo.processInfo.systemUptime)
    }

    private func isStableNearby(_ uuid: UUID) -> Bool {
        guard nearbyUUIDs.contains(uuid), let rssi = monitoredRSSI[uuid] else { return false }
        return rssi >= lockRSSI
    }

    private func windowLength(for uuid: UUID, at time: TimeInterval) -> TimeInterval {
        if lastReadAtMap[uuid] != nil { return 2 * Self.activeInterval + 0.5 }
        return advertisementTimings[uuid]?.window(at: time) ?? 2
    }

    private var samplingInterval: TimeInterval {
        confirmationTime / Double(Self.sampledRounds + 1)
    }

    private func considerSampling(at now: TimeInterval) {
        guard confirmationTime > 10, !scanMode, scanPhase == .continuous, let scanStartedAt,
              now - scanStartedAt >= 15, confirmations.isEmpty else { return }
        // An absent, unarmed selection shares the full sampled window for rediscovery.
        // Only armed devices can accrue misses. Never sample while nobody is ready.
        let targets = advertisementTargets.intersection(nearbyUUIDs)
        guard !nearbyUUIDs.isEmpty, !advertisementTargets.isEmpty, targets.isSubset(of: noConnectUUIDs),
              nearbyUUIDs.allSatisfy(isStableNearby),
              targets.allSatisfy({ advertisementTimings[$0]?.isCalibrated(at: now) == true }) else { return }
        let window = targets.map { windowLength(for: $0, at: now) }.max() ?? 2
        // The last two segments must fit the third sample and two windows of continuous listening.
        guard samplingInterval - window >= 2, 3 * window <= 2 * samplingInterval else { return }

        bleLog.notice("Sampling started. Window=\(window)s interval=\(self.samplingInterval)s")
        startSample(at: now, window: window)
    }

    private func startSample(at now: TimeInterval, window: TimeInterval) {
        scanPhase = .sampling(startedAt: now, window: window)
        qualifiedInWindow.removeAll()
        for uuid in advertisementTargets {
            latestRSSIs.removeValue(forKey: uuid)
        }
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
            for uuid in unconfirmed {
                var confirmation = confirmations[uuid] ?? Confirmation(startedAt: startedAt, window: window)
                confirmation.failedSamples += 1
                confirmations[uuid] = confirmation
                bleLog.notice("Sample missed. Device=\(uuid.logID) round=\(confirmation.failedSamples) window=\(window)s")
            }
            let nextSampleAt = startedAt + samplingInterval
            if now >= nextSampleAt || confirmations.values.contains(where: { $0.failedSamples >= Self.sampledRounds }) {
                resumeContinuousScanning()
                return
            }

            scanPhase = .waiting(window: window)
            updateScanning()
            scheduleScanPhase(at: nextSampleAt)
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

    private func getEstimatedRSSI(uuid: UUID, rssi: Int) -> Int {
        var samples = latestRSSIs[uuid, default: []]
        if samples.count == latestN {
            samples.removeFirst()
        }
        samples.append(rssi)
        latestRSSIs[uuid] = samples
        // Thresholds are integers. Floor preserves comparisons for e.g. −70.8 < −70.
        return Int(floor(Double(samples.reduce(0, +)) / Double(samples.count)))
    }

    private func recordDeparture(_ uuid: UUID, evidence: DepartureEvidence) {
        confirmations.removeValue(forKey: uuid)
        advertisementTimings.removeValue(forKey: uuid)
        if evidence.reason == .lost {
            lastSignals.removeValue(forKey: uuid)
            monitoredRSSI.removeValue(forKey: uuid)
            latestRSSIs.removeValue(forKey: uuid)
        }
        // Only a device that was confirmed nearby can generate a departure.
        if nearbyUUIDs.remove(uuid) != nil, isMonitoring, canScan {
            departedUUIDs.insert(uuid)
            if scanPhase != .continuous {
                resumeContinuousScanning()
            }
            delegate?.deviceDidLeave(uuid, evidence: evidence)
        }
    }

    private func listeningSince(_ lastSignal: TimeInterval, for uuid: UUID) -> TimeInterval? {
        if lastReadAtMap[uuid] != nil { return lastSignal }
        guard scanPhase == .continuous, centralMgr.isScanning, let scanStartedAt else { return nil }
        // Falling back from active reads mid-confirmation keeps the evidence already
        // collected on that link. Interrupted scans clear their confirmations separately.
        if let confirmation = confirmations[uuid], confirmation.failedSamples == 0,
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
        var departures: [(UUID, DepartureEvidence)] = []
        func checkAgain(at time: TimeInterval) {
            nextCheck = min(nextCheck ?? time, time)
        }

        for (uuid, signal) in lastSignals {
            let lastSignal = signal.time
            guard nearbyUUIDs.contains(uuid) else {
                if now >= lastSignal + discoveryLifetime {
                    lastSignals.removeValue(forKey: uuid)
                    if monitoredRSSI.removeValue(forKey: uuid) != nil { readingExpired = true }
                    latestRSSIs.removeValue(forKey: uuid)
                } else {
                    checkAgain(at: lastSignal + discoveryLifetime)
                }
                continue
            }
            let deadline: TimeInterval
            let silent: Bool
            if let confirmation = confirmations[uuid], confirmation.failedSamples > 0 {
                beginRecovery(for: uuid, at: now)
                guard let continuousSince = listeningSince(confirmation.startedAt, for: uuid) else { continue }
                silent = now >= max(lastSignal, continuousSince) + confirmation.window
                // Weak packets do not reset a sampled departure. A qualifying reading clears it.
                deadline = max(confirmation.startedAt + confirmationTime, continuousSince + 2 * confirmation.window)
            } else {
                guard let listening = listeningSince(lastSignal, for: uuid) else { continue }
                let window = confirmations[uuid]?.window ?? windowLength(for: uuid, at: lastSignal)
                let silenceAt = listening + window
                silent = now >= silenceAt
                if silent, confirmations[uuid] == nil {
                    bleLog.notice("Signal missing. Device=\(uuid.logID) window=\(window)s")
                    confirmations[uuid] = Confirmation(startedAt: silenceAt, window: window)
                }
                guard let confirmation = confirmations[uuid],
                      let continuousSince = listeningSince(confirmation.startedAt, for: uuid) else {
                    checkAgain(at: silenceAt)
                    continue
                }
                // A weak packet following silence is still negative evidence, not a new wait.
                let evidenceAt = silent ? min(listening, continuousSince) + 2 * window
                    : continuousSince + min(window, confirmationTime)
                deadline = max(confirmation.startedAt + confirmationTime, evidenceAt)
                if !silent, now < deadline { checkAgain(at: silenceAt) }
            }
            if silent, monitoredRSSI.removeValue(forKey: uuid) != nil { readingExpired = true }
            guard let confirmation = confirmations[uuid] else { continue }
            if now >= deadline {
                let elapsed = now - confirmation.startedAt
                bleLog.notice("Departure confirmed. Device=\(uuid.logID) silent=\(silent) elapsed=\(elapsed)s")
                departures.append((uuid, DepartureEvidence(
                    reason: silent ? .lost : .away, lastRSSI: signal.raw, smoothedRSSI: signal.smoothed,
                    secondsSinceReading: now - lastSignal, connectedRead: signal.connectedRead,
                    threshold: lockRSSI, confirmationSeconds: Int(confirmationTime),
                    elapsed: elapsed, failedSamples: confirmation.failedSamples
                )))
            } else {
                if lastReadAtMap[uuid] == nil { beginRecovery(for: uuid, at: now) }
                // Delay only the UI. Every device keeps its original evidence and deadline.
                let showAt = confirmation.startedAt + (confirmationTime == 10 ? 2 : 5)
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
        for (uuid, var recovery) in recoveries where recovery.checksLeft > 0 {
            guard activeModeTimers[uuid] == nil, connectionTimers[uuid] == nil, recovery.earlyAttempts < 2 else { continue }
            if now >= recovery.nextCheck {
                due.insert(uuid)
                recovery.checksLeft -= 1
                recovery.nextCheck = now + Self.activeInterval
                recoveries[uuid] = recovery
            }
            if recovery.checksLeft > 0 { checkAgain(at: recovery.nextCheck) }
        }
        if !due.isEmpty { recoverConnectedTargets(due, at: now) }
        let countdownChanged = displayedCountdown != countdown
        displayedCountdown = countdown
        scheduleConfirmationCheck(at: nextCheck)
        for (uuid, evidence) in departures {
            recordDeparture(uuid, evidence: evidence)
        }
        if statusChanged || readingExpired || countdownChanged || !departures.isEmpty {
            delegate?.monitoringDidChange()
        }
    }

    func updateMonitoredPeripheral(uuid: UUID, rssi: Int) {
        guard isMonitoring, monitoredUUIDs.contains(uuid) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let previousSignal = lastSignals[uuid]?.time
        let becameNearby = rssi >= lockRSSI && nearbyUUIDs.insert(uuid).inserted
        if becameNearby {
            latestRSSIs.removeValue(forKey: uuid)
            bleLog.notice("Device confirmed nearby. Device=\(uuid.logID)")
            if scanPhase != .continuous { resumeContinuousScanning() }
        } else if let previousSignal, now - previousSignal >= 2 * windowLength(for: uuid, at: previousSignal) {
            // Don't average a new weak packet with strong packets from before a long absence.
            latestRSSIs.removeValue(forKey: uuid)
        }

        let estimatedRSSI = getEstimatedRSSI(uuid: uuid, rssi: rssi)
        lastSignals[uuid] = Signal(time: now, raw: rssi, smoothed: estimatedRSSI, connectedRead: lastReadAtMap[uuid] != nil)
        let firstReading = monitoredRSSI.updateValue(estimatedRSSI, forKey: uuid) == nil
        let returned = (becameNearby || estimatedRSSI >= lockRSSI) && departedUUIDs.remove(uuid) != nil
        // Time spent waiting for the first packet is not an advertising interval.
        if !becameNearby, scanPhase == .continuous, noConnectUUIDs.contains(uuid), rssi >= lockRSSI,
           let scanStartedAt, let previousSignal, previousSignal >= scanStartedAt {
            advertisementTimings[uuid, default: AdvertisementTiming()].record(gap: now - previousSignal, at: now)
        }
        if nearbyUUIDs.contains(uuid) {
            let isSamplingAdvertisement = if case .sampling = scanPhase { lastReadAtMap[uuid] == nil } else { false }
            let checkingSample = isSamplingAdvertisement || (confirmations[uuid]?.failedSamples ?? 0) > 0
            let qualifiesByAverage = estimatedRSSI >= lockRSSI && (!checkingSample || (latestRSSIs[uuid]?.count ?? 0) >= 2)
            // First arming uses only the user's threshold. A packet meeting even
            // the strictest setting also qualifies immediately on later samples.
            if becameNearby || rssi >= Self.thresholds[0] || qualifiesByAverage {
                recoveries.removeValue(forKey: uuid)
                if let cancelled = confirmations.removeValue(forKey: uuid) {
                    bleLog.notice("Signal recovered. Device=\(uuid.logID) elapsed=\(now - cancelled.startedAt)s")
                }
                if isSamplingAdvertisement, qualifiedInWindow.insert(uuid).inserted,
                   advertisementTargets.isSubset(of: qualifiedInWindow) {
                    advanceScanPhase(at: now)
                }
            } else if !checkingSample, confirmations[uuid] == nil {
                let confirmation = Confirmation(startedAt: now, window: windowLength(for: uuid, at: now))
                bleLog.notice("Weak signal. Device=\(uuid.logID) window=\(confirmation.window)s")
                confirmations[uuid] = confirmation
            }
        }
        checkConfirmations(at: now, statusChanged: becameNearby || returned || firstReading)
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

    func connectMonitoredPeripheral(uuid: UUID) {
        guard isMonitoring else { return }
        guard !noConnectUUIDs.contains(uuid) else { return }
        guard let p = monitoredPeripherals[uuid] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastAttempt = lastConnectAttemptAt[uuid], now < lastAttempt + Self.connectInterval {
            return
        }

        guard p.state == .disconnected && centralMgr.state == .poweredOn else { return }
        lastConnectAttemptAt[uuid] = now
        bleLog.debug("Connecting device=\(uuid.logID)")
        centralMgr.connect(p, options: nil)
        connectionTimers[uuid]?.invalidate()
        let timer = Timer(timeInterval: 60, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.connectionTimers.removeValue(forKey: uuid)
                guard self.monitoredPeripherals[uuid]?.state == .connecting else { return }
                bleLog.warning("Connection timeout. Device=\(uuid.logID)")
                self.monitorAdvertisements(uuid: uuid, retryAfter: 300)
            }
        }
        connectionTimers[uuid] = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    //MARK:- CBCentralManagerDelegate start

    nonisolated func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String : Any],
                        rssi RSSI: NSNumber)
    {
        let connectable = advertisementData[CBAdvertisementDataIsConnectable] as? Bool
        let manufacturer = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let excluded = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.contains(ExposureNotification) == true
        MainActor.assumeIsolated {
            guard shouldScan, RSSI.intValue != 127 else { return }
            let rssi = min(RSSI.intValue, 0)
            if isMonitoring, monitoredUUIDs.contains(peripheral.identifier) {
                let uuid = peripheral.identifier
                monitoredPeripherals[uuid] = peripheral

                // A non-connectable packet describes this advertisement only. It must not
                // cancel a working connection or suppress all future connection attempts.
                if activeModeTimers[uuid] == nil {
                    if shouldAvoidConnecting(peripheral, localName: localName, manufacturer: manufacturer) {
                        monitorAdvertisements(uuid: uuid)
                    } else if connectable == false {
                        if connectionTimers[uuid] == nil {
                            monitorAdvertisements(uuid: uuid, retryAfter: 8)
                        }
                    } else if let cooldown = connectCooldownUntil[uuid],
                              cooldown <= ProcessInfo.processInfo.systemUptime,
                              noConnectUUIDs.remove(uuid) != nil {
                        connectCooldownUntil.removeValue(forKey: uuid)
                        resumeContinuousScanning()
                    }
                }

                if lastReadAtMap[uuid] == nil {
                    updateMonitoredPeripheral(uuid: uuid, rssi: rssi)
                }
                if connectable != false, activeModeTimers[uuid] == nil {
                    connectMonitoredPeripheral(uuid: uuid)
                }
            }

            guard scanMode, !excluded else { return }

            let uuid = peripheral.identifier
            let device: Device
            if let discovered = devices[uuid] {
                device = discovered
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
            guard isMonitoring, monitoredPeripherals[uuid] === peripheral,
                  !noConnectUUIDs.contains(uuid) else {
                cancelConnectionIfNeeded(peripheral)
                return
            }
            peripheral.delegate = self
            if scanMode {
                peripheral.discoverServices([DeviceInformation])
            }
            connectionTimers.removeValue(forKey: uuid)?.invalidate()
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
            guard isMonitoring, monitoredPeripherals[peripheral.identifier] === peripheral else { return }
            bleLog.warning("Connection failed. Device=\(peripheral.identifier.logID) code=\((error as NSError?)?.code ?? 0)")
            monitorAdvertisements(uuid: peripheral.identifier, retryAfter: 300)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?)
    {
        MainActor.assumeIsolated {
            guard isMonitoring, monitoredPeripherals[peripheral.identifier] === peripheral else { return }
            monitorAdvertisements(uuid: peripheral.identifier, retryAfter: error == nil ? 8 : 300)
        }
    }

    //MARK:CBCentralManagerDelegate end -

    //MARK:- CBPeripheralDelegate start

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        MainActor.assumeIsolated {
            let uuid = peripheral.identifier
            guard isMonitoring, monitoredPeripherals[uuid] === peripheral,
                  !noConnectUUIDs.contains(uuid),
                  error == nil, RSSI.intValue != 127 else { return }
            let firstActiveRead = lastReadAtMap.updateValue(ProcessInfo.processInfo.systemUptime, forKey: uuid) == nil
            updateMonitoredPeripheral(uuid: uuid, rssi: min(RSSI.intValue, 0))
            if firstActiveRead {
                updateScanning()
            }
        }
    }

    private func startActiveReads(_ uuid: UUID) {
        activeModeTimers[uuid]?.invalidate()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: Self.activeInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let peripheral = self.monitoredPeripherals[uuid] else { return }
                let lastRead = self.lastReadAtMap[uuid] ?? startedAt
                let readTimeout = min(10, self.confirmationTime / 2)
                if ProcessInfo.processInfo.systemUptime > lastRead + readTimeout {
                    bleLog.warning("RSSI reads timed out. Resuming advertisement monitoring.")
                    self.monitorAdvertisements(uuid: uuid, retryAfter: 300)
                } else if peripheral.state == .connected {
                    peripheral.readRSSI()
                }
            }
        }
        activeModeTimers[uuid] = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            if let services = peripheral.services {
                for service in services {
                    if service.uuid == DeviceInformation {
                        peripheral.discoverCharacteristics([ManufacturerName, ModelName], for: service)
                    }
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?)
    {
        MainActor.assumeIsolated {
            if let chars = service.characteristics {
                for chara in chars {
                    if chara.uuid == ManufacturerName || chara.uuid == ModelName {
                        peripheral.readValue(for:chara)
                    }
                }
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
                device.manufacture = name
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
    //MARK:CBPeripheralDelegate end -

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
        for uuid in advertisementTargets {
            confirmations.removeValue(forKey: uuid)
        }
        scanStartedAt = nil
        resumeContinuousScanning()
    }

    override init() {
        super.init()
        centralMgr = CBCentralManager(delegate: self, queue: nil)
    }
}
