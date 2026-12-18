//
//  DanaKitPumpManager+DeviceHandoff.swift
//  DanaKit
//
//  Sharing the pump with another controller: export, adopt, release, take, report, and the delivered total both
//  controllers audit against.
//
//  A Dana lets one controller connect at a time, and lets in whoever holds its keys: the export carries them. The host
//  keeps one controller at a time (one releases before the other takes). The controller that adopts takes on the temp
//  basal running at export under the exporter's identity; a bolus under way stays with the controller that started it,
//  which books it. A controller taking the pump back books nothing from the other's report: the other's records carry
//  its delivery.
//
//  A Dana keeps no running total: it shows the day's total (reset at the pump's midnight) and keeps one record per
//  finished day. The delivered total is built from those (`DanaDeliveryOdometer`); both controllers carry the same
//  starting day and count from the pump's own figures, so they agree.
//

import Foundation
import LoopKit

extension DanaKitPumpManagerState {
    /// What this controller keeps for itself: whether it has let the pump go, its link, and how it connects. Its
    /// Bluetooth handle travels, as a stand-in: an adopter without a handle of its own tries it, finds nothing under
    /// it, and scans for the pump by name (with no handle at all the driver takes the pump for one never set up).
    static let localKeys = ["controlReleased", "controlTakenAt", "isConnected", "isUsingContinuousMode"]
    /// The means to connect: never in a report
    static let keyKeys = ["ble5Keys", "pairingKey", "randomPairingKey", "randomSyncKey", "devicePassword"]

    /// For another controller: the pump's facts and the means to connect, none of this controller's relationship to
    /// it. A bolus under way stays with this controller, which books it.
    var shared: [String: Any] {
        var raw = rawValue
        Self.localKeys.forEach { raw[$0] = nil }
        raw["bolusDose"] = nil
        raw["bolusState"] = nil
        return raw
    }

    /// For the controller that let the pump go: the shared facts without the means to connect.
    var reported: [String: Any] {
        var raw = shared
        Self.keyKeys.forEach { raw[$0] = nil }
        return raw
    }

    static func adopted(_ configuration: SharedPluginConfiguration, localState: [String: Any]?) -> DanaKitPumpManagerState? {
        guard configuration.managerIdentifier == "Dana" else { return nil }
        var state = DanaKitPumpManagerState(rawValue: configuration.state)
        guard state.isOnBoarded, let name = state.deviceName else { return nil }
        // This controller's own handle, when it has met this pump. Else the exporter's, which means nothing here: the
        // scan that follows finds the pump by its name and keeps the handle it finds (BluetoothManager).
        state.bleIdentifier = handle(in: localState, forName: name) ?? state.bleIdentifier
        state.controlReleased = false
        state.controlTakenAt = Date.now
        state.isConnected = false
        // One connection per command: the other controller connects between this one's commands' links
        state.isUsingContinuousMode = false
        return state
    }

    static func handle(in localState: [String: Any]?, forName name: String) -> String? {
        guard let localState, localState["deviceName"] as? String == name else { return nil }
        return localState["bleIdentifier"] as? String
    }
}

// MARK: - Configuration sharing

extension DanaKitPumpManager: PluginConfigurationSharing {
    // `init(adopting:localState:)` is in the class itself (a required initializer): DanaKitPumpManager.swift

    public func exportConfiguration() -> SharedPluginConfiguration {
        SharedPluginConfiguration(managerIdentifier: pluginIdentifier, asOf: state.lastStatusDate, state: state.shared)
    }

    public var localState: [String: Any]? {
        guard let name = state.deviceName, let handle = state.bleIdentifier else { return nil }
        return ["deviceName": name, "bleIdentifier": handle]
    }
}

// MARK: - Exclusive control

extension DanaKitPumpManager: ExclusiveDeviceControl {
    public var isControlReleased: Bool {
        state.controlReleased
    }

    public var hasDevice: Bool {
        state.isOnBoarded
    }

    /// Stops connecting to the pump and ends the link it has; keys and handle are kept.
    public func releaseControl() {
        guard !state.controlReleased else { return }
        state.controlReleased = true
        notifyStateDidChange()
        if bluetooth.isConnected, let peripheral = bluetooth.peripheral {
            bluetooth.disconnect(peripheral, force: true)
        }
        log.info("[release] control released; the link is dropped and not reconnected")
    }

    /// Lifts a release and connects: by the handle when this controller has one, else by a search for the pump's name.
    public func takeControl() {
        if state.controlReleased {
            log.info("[take] taking control again")
            state.controlReleased = false
        }
        state.controlTakenAt = Date.now
        (bluetooth as? ContinousBluetoothManager)?.forcedDisconnect = false
        notifyStateDidChange()

        log.info("[take] connecting\(state.bleIdentifier == nil ? " (search)" : "")")
        syncPump { [weak self] synced in
            guard let self else { return }
            log.info("[take] \(synced != nil ? "pump answered" : "no answer yet")")
            if synced != nil {
                self.pumpDelegate.notify { delegate in
                    await delegate?.deviceManagerControlDidBecomeReady(self)
                }
            }
        }
    }

    /// The pump has answered since control was taken
    public var isControlReady: Bool {
        guard !state.controlReleased else { return false }
        guard let takenAt = state.controlTakenAt else { return true }
        return state.lastStatusDate >= takenAt
    }

    public static func takeControlNeedsSearch(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) -> Bool {
        guard let name = DanaKitPumpManagerState(rawValue: configuration.state).deviceName else { return false }
        return DanaKitPumpManagerState.handle(in: localState, forName: name) == nil
    }

    public func exportStateReport() -> DeviceStateReport {
        DeviceStateReport(managerIdentifier: pluginIdentifier, asOf: state.lastStatusDate,
                          state: state.isOnBoarded ? ["pump": state.reported] : [:])
    }

    /// The borrower's latest report, taken on while released. Same pump: its facts, and the running basal under its
    /// identity. Nothing is booked from it.
    public func syncDeviceState(from report: DeviceStateReport) async {
        guard state.controlReleased, report.managerIdentifier == pluginIdentifier else { return }
        guard let raw = report.state["pump"] as? [String: Any] else {
            log.info("[release] the other controller reports no pump; this copy is kept")
            return
        }
        let reported = DanaKitPumpManagerState(rawValue: raw)
        guard reported.deviceName == state.deviceName else {
            log.info("[release] the other controller reports a different pump; this copy is kept")
            return
        }
        state.reservoirLevel = reported.reservoirLevel
        state.batteryRemaining = reported.batteryRemaining
        state.lastStatusDate = reported.lastStatusDate
        // History before this was the other controller's to book
        state.lastStatusPumpDateTime = reported.lastStatusPumpDateTime
        state.pumpTime = reported.pumpTime
        state.pumpTimeSyncedAt = reported.pumpTimeSyncedAt
        state.basalDeliveryOrdinal = reported.basalDeliveryOrdinal
        state.basalDose = reported.basalDose
        state.bolusDose = nil
        state.bolusState = .noBolus
        state.odometer = reported.odometer
        notifyStateDidChange()
        log.info("[release] pump state brought up to date from the other controller's report")
    }
}

// MARK: - Delivered-total odometer

extension DanaKitPumpManager: PumpDeliveryOdometer {
    /// The finished days' totals since the count began, and today's at the last read. Unknown while a finished day's
    /// record has not been read.
    public var deliveredUnits: (units: Double, at: Date)? {
        guard let odometer = state.odometer, !odometer.awaitingRecord else { return nil }
        return (odometer.closed + odometer.today, odometer.at)
    }

    /// The pump counts its totals in hundredths of a unit
    public var deliveryPulseUnits: Double { 0.01 }

    public func refreshDeliveredUnits() async -> Bool {
        await withCheckedContinuation { done in
            syncPump { synced in done.resume(returning: synced != nil) }
        }
    }

    /// Only this controller's own bolus: the pump's status says a bolus runs, not who started it or how long it has.
    public var bolusUnderWayEndsAt: Date? {
        guard let dose = state.bolusDose, dose.expectedEndDate > Date.now else { return nil }
        return dose.expectedEndDate
    }

    /// The day's total from a status read, while connected. A new day closes the days before it, from their records.
    func readDeliveredTotal(dailyTotal: Double) {
        guard dailyTotal >= 0 else { return }
        let now = Date.now
        // The pump's own clock decides the day: its total resets at its midnight
        let pumpNow = state.pumpTime.flatMap { time in
            state.pumpTimeSyncedAt.map { time.addingTimeInterval(now.timeIntervalSince($0)) }
        } ?? now
        let day = Calendar.current.startOfDay(for: pumpNow)

        guard var odometer = state.odometer else {
            state.odometer = DanaDeliveryOdometer(day: day, closed: 0, today: dailyTotal, at: now)
            return
        }
        guard day > odometer.day else {
            odometer.today = dailyTotal
            odometer.at = now
            state.odometer = odometer
            return
        }

        guard let finished = readDailyTotals(from: odometer.day, before: day) else {
            log.warning("[odometer] the record of a finished day is not readable yet; the total is unknown until it is")
            odometer.awaitingRecord = true
            state.odometer = odometer
            return
        }
        odometer.closed += finished
        odometer.day = day
        odometer.today = dailyTotal
        odometer.at = now
        odometer.awaitingRecord = false
        state.odometer = odometer
        log.info("[odometer] day closed; delivered \(odometer.closed + odometer.today) U since the count began")
    }

    /// The total of the finished days from `first` up to `day`, from the pump's daily records; nil unless every day
    /// has its record.
    private func readDailyTotals(from first: Date, before day: Date) -> Double? {
        do {
            let on = try bluetooth.writeMessage(
                DanaGeneralSetHistoryUploadMode(options: PacketGeneralSetHistoryUploadMode(mode: 1))
            )
            guard on.success else { return nil }
            defer {
                _ = try? bluetooth.writeMessage(
                    DanaGeneralSetHistoryUploadMode(options: PacketGeneralSetHistoryUploadMode(mode: 0))
                )
            }
            let result = try bluetooth.writeMessage(
                DanaHistoryDaily(options: PacketHistoryBase(from: first.addingTimeInterval(-1), usingUtc: state.usingUtc))
            )
            guard result.success, let items = result.data as? [HistoryItem] else { return nil }

            var totals: [Date: Double] = [:]
            for item in items where item.code == HistoryCode.RECORD_TYPE_DAILY {
                // The day as the record carries it: year, month, day. Its parsed timestamp also reads the totals as a
                // time of day, which can move it to another day.
                guard item.raw.count >= DataStart + 4, let recordDay = Calendar.current.date(from: DateComponents(
                    year: 2000 + Int(item.raw[DataStart + 1]),
                    month: Int(item.raw[DataStart + 2]),
                    day: Int(item.raw[DataStart + 3])
                )) else { continue }
                totals[recordDay] = (item.dailyBasal ?? 0) + (item.dailyBolus ?? 0)
            }

            var sum = 0.0
            var cursor = first
            while cursor < day {
                guard let total = totals[cursor] else { return nil }
                sum += total
                cursor = Calendar.current.date(byAdding: .day, value: 1, to: cursor)!
            }
            return sum
        } catch {
            log.error("[odometer] daily records not read: \(error.localizedDescription)")
            return nil
        }
    }
}

/// The pump's delivered total, built from its daily totals. Shared with the other controller, so both count from the
/// same day.
public struct DanaDeliveryOdometer: RawRepresentable, Equatable {
    public typealias RawValue = [String: Any]

    /// The pump day the count is at (start of day)
    var day: Date
    /// Units given on the days before `day`, since the count began
    var closed: Double
    /// The day's total at the last read, and when
    var today: Double
    var at: Date
    /// A finished day's record has not been read: the total is unknown until it is
    var awaitingRecord = false

    init(day: Date, closed: Double, today: Double, at: Date) {
        self.day = day
        self.closed = closed
        self.today = today
        self.at = at
    }

    public init?(rawValue: RawValue) {
        guard let day = rawValue["day"] as? Date, let closed = rawValue["closed"] as? Double,
              let today = rawValue["today"] as? Double, let at = rawValue["at"] as? Date else { return nil }
        self.init(day: day, closed: closed, today: today, at: at)
        awaitingRecord = rawValue["awaitingRecord"] as? Bool ?? false
    }

    public var rawValue: RawValue {
        ["day": day, "closed": closed, "today": today, "at": at, "awaitingRecord": awaitingRecord]
    }
}
