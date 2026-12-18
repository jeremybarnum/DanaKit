@testable import DanaKit
import LoopKit
import XCTest

/// Sharing the pump with another controller: what an export carries, what an adopter keeps, and what a report brings
/// to the controller that let the pump go (DanaKitPumpManager+DeviceHandoff.swift).
final class DeviceHandoffTests: XCTestCase {
    private func onboardedState() -> DanaKitPumpManagerState {
        var state = DanaKitPumpManagerState(basalSchedule: Array(repeating: 1, count: 24))
        state.isOnBoarded = true
        state.deviceName = "VJX00016FI"
        state.bleIdentifier = "11111111-1111-1111-1111-111111111111"
        state.hwModel = 0x09
        state.ble5Keys = Data([1, 2, 3, 4, 5, 6])
        state.isUsingContinuousMode = true
        state.controlReleased = false
        state.bolusDose = UnfinalizedDose(units: 1, duration: 40, activationType: .manualNoRecommendation, insulinType: nil)
        state.basalDose = UnfinalizedDose(tempRate: 2, duration: .minutes(30), insulinType: nil, automatic: true,
                                          doseId: UUID())
        state.odometer = DanaDeliveryOdometer(day: Calendar.current.startOfDay(for: Date()), closed: 12.5, today: 3.25,
                                              at: Date())
        return state
    }

    private func export(_ state: DanaKitPumpManagerState) -> SharedPluginConfiguration {
        SharedPluginConfiguration(managerIdentifier: "Dana", asOf: Date(), state: state.shared)
    }

    func testExportCarriesTheKeysAndTheRunningBasalNotTheBolusOrTheHandle() {
        let shared = onboardedState().shared
        XCTAssertNotNil(shared["ble5Keys"])
        XCTAssertNotNil(shared["basalDose"])
        XCTAssertNotNil(shared["odometer"])
        XCTAssertNil(shared["bolusDose"])
        for key in DanaKitPumpManagerState.localKeys {
            XCTAssertNil(shared[key], key)
        }
    }

    func testReportCarriesNoKeys() {
        let reported = onboardedState().reported
        for key in DanaKitPumpManagerState.keyKeys {
            XCTAssertNil(reported[key], key)
        }
        XCTAssertNotNil(reported["lastStatusPumpDateTime"])
    }

    func testAdopterKeepsItsOwnHandleForThisPump() {
        let local = ["deviceName": "VJX00016FI", "bleIdentifier": "22222222-2222-2222-2222-222222222222"]
        let phone = onboardedState()
        let adopted = DanaKitPumpManagerState.adopted(export(phone), localState: local)
        XCTAssertEqual(adopted?.bleIdentifier, "22222222-2222-2222-2222-222222222222")
        XCTAssertEqual(adopted?.isUsingContinuousMode, false)
        XCTAssertEqual(adopted?.controlReleased, false)
        // The running temp basal, under the exporter's identity
        XCTAssertNotNil(phone.basalDose.doseId)
        XCTAssertEqual(adopted?.basalDose.doseId, phone.basalDose.doseId)
    }

    func testAdopterWithoutAHandleSearchesByName() {
        let other = ["deviceName": "AAA11111BB", "bleIdentifier": "33333333-3333-3333-3333-333333333333"]
        XCTAssertTrue(DanaKitPumpManager.takeControlNeedsSearch(adopting: export(onboardedState()), localState: other))
        XCTAssertTrue(DanaKitPumpManager.takeControlNeedsSearch(adopting: export(onboardedState()), localState: nil))
        let same = ["deviceName": "VJX00016FI", "bleIdentifier": "33333333-3333-3333-3333-333333333333"]
        XCTAssertFalse(DanaKitPumpManager.takeControlNeedsSearch(adopting: export(onboardedState()), localState: same))
    }

    func testAdopterWithoutAHandleGetsTheExportersToStartAScan() {
        // With no handle the driver takes the pump for one never set up and does not connect at all; with a handle it
        // does not know, it scans, and the scan finds the pump by its name (BluetoothManager).
        let adopted = DanaKitPumpManagerState.adopted(export(onboardedState()), localState: nil)
        XCTAssertEqual(adopted?.bleIdentifier, "11111111-1111-1111-1111-111111111111")
    }

    func testNoAdoptionOfAPumpNotSetUp() {
        var state = onboardedState()
        state.isOnBoarded = false
        XCTAssertNil(DanaKitPumpManagerState.adopted(export(state), localState: nil))
    }

    func testOdometerSurvivesTheExport() {
        let phone = onboardedState()
        let adopted = DanaKitPumpManagerState.adopted(export(phone), localState: nil)
        XCTAssertEqual(adopted?.odometer, phone.odometer)
    }

    func testReportBringsHistoryPointAndBasalAndDropsOwnBolus() async {
        var phone = onboardedState()
        phone.controlReleased = true
        phone.lastStatusPumpDateTime = Date(timeIntervalSinceNow: -3600)
        let manager = DanaKitPumpManager(state: phone)

        var watch = onboardedState()
        watch.lastStatusPumpDateTime = Date()
        watch.basalDose = UnfinalizedDose(tempRate: 0.5, duration: .minutes(30), insulinType: nil, automatic: true,
                                          doseId: UUID())
        watch.odometer = DanaDeliveryOdometer(day: Calendar.current.startOfDay(for: Date()), closed: 12.5, today: 4,
                                              at: Date())
        let report = DeviceStateReport(managerIdentifier: "Dana", asOf: Date(), state: ["pump": watch.reported])

        await manager.syncDeviceState(from: report)

        XCTAssertEqual(manager.state.lastStatusPumpDateTime, watch.lastStatusPumpDateTime)
        XCTAssertEqual(manager.state.basalDose.doseId, watch.basalDose.doseId)
        XCTAssertNil(manager.state.bolusDose)
        XCTAssertEqual(manager.deliveredUnits?.units, 16.5)
        // Its own keys and handle stay
        XCTAssertEqual(manager.state.bleIdentifier, phone.bleIdentifier)
        XCTAssertEqual(manager.state.ble5Keys, phone.ble5Keys)
    }

    func testOdometerUnknownWhileAFinishedDayIsUnread() {
        var odometer = DanaDeliveryOdometer(day: Date(), closed: 1, today: 2, at: Date())
        odometer.awaitingRecord = true
        var state = onboardedState()
        state.odometer = odometer
        let manager = DanaKitPumpManager(state: state)
        XCTAssertNil(manager.deliveredUnits)
    }
}
