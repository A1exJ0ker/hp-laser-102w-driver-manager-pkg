import XCTest
import Foundation

final class CUPSQueueDiscoveryTests: XCTestCase {
    func testReadOnlyPolicyKeepsLocalizedQueueNamesButRejectsOptions() {
        XCTAssertEqual(
            CUPSQueueDiscoveryManager.parseQueueNames("Existing_上午\n-l\n"),
            ["Existing_上午"]
        )
        XCTAssertTrue(DetectionCommandPolicy.isReadOnlyLPStatArguments(["-v", "Existing_上午"]))
        XCTAssertFalse(DetectionCommandPolicy.isReadOnlyLPStatArguments(["-v", "-e"]))
    }

    func testQueueNameParsingDeduplicatesAndSorts() {
        let names = CUPSQueueDiscoveryManager.parseQueueNames(
            " Queue_B \nQueue_A\n\nQueue_B\n"
        )

        XCTAssertEqual(names, ["Queue_A", "Queue_B"])
    }

    func testPPDParsingExtractsIdentityAndFilters() {
        let details = CUPSQueueDiscoveryManager.parsePPD(
            """
            *Manufacturer: "HP"
            *ModelName: "HP Laser 10x Series"
            *NickName: "HP Laser 10x Series, 2.0.0"
            *cupsFilter: "application/vnd.cups-raster 0 /usr/local/libexec/cups/filter/rastertoqpdl"
            """
        )

        XCTAssertEqual(details.manufacturer, "HP")
        XCTAssertEqual(details.modelName, "HP Laser 10x Series")
        XCTAssertEqual(
            details.nickName,
            "HP Laser 10x Series, 2.0.0"
        )
        XCTAssertEqual(
            details.filterPaths,
            ["/usr/local/libexec/cups/filter/rastertoqpdl"]
        )
    }

    func testRedactedDeviceURIHidesCredentialsAndQuery() {
        let queue = CUPSQueueSnapshot(
            queueName: "Test_Queue",
            ownership: .unmanaged,
            detail: "",
            deviceURI: "ipps://user:secret@printer.local:631/ipp/print?token=hidden",
            isEnabled: true,
            isAcceptingRequests: true,
            ppdPath: "/etc/cups/ppd/Test_Queue.ppd",
            ppdExists: true,
            ppdReadable: true,
            ppdManufacturer: "HP",
            ppdModelName: "HP Laser 10x Series",
            ppdNickName: "HP Laser 10x Series",
            cupsFilterPaths: [],
            missingFilterPaths: [],
            inspectionFailed: false,
            duplicateQueueNames: []
        )

        XCTAssertEqual(
            queue.redactedDeviceURI,
            "ipps://printer.local:631/ipp/print"
        )
    }

    func testDeviceURIParsingHandlesLocalizedChineseOutput() {
        let uri = CUPSQueueDiscoveryManager.parseDeviceURI(
            "用于Fixture_Queue的设备：ipp://fixture-printer.local:631/ipp/print",
            queueName: "Fixture_Queue"
        )

        XCTAssertEqual(
            uri,
            "ipp://fixture-printer.local:631/ipp/print"
        )
    }

    func testDeviceURIParsingHandlesEnglishOutput() {
        let uri = CUPSQueueDiscoveryManager.parseDeviceURI(
            "device for Fixture_Queue: ipp://printer.local:631/ipp/print",
            queueName: "Fixture_Queue"
        )

        XCTAssertEqual(uri, "ipp://printer.local:631/ipp/print")
    }

    func testDeviceURIParsingHandlesDNSSDServiceURI() {
        let rawURI = "dnssd://HP%20Laser%20102w%20(00%3A00%3A01)._ipp._tcp.local./?uuid=00000000-0000-4000-8000-000000000001"
        let uri = CUPSQueueDiscoveryManager.parseDeviceURI(
            "用于HP_Laser_102w的设备：\(rawURI)",
            queueName: "HP_Laser_102w"
        )

        XCTAssertEqual(uri, rawURI)
    }

    func testDeviceURIParsingReturnsNilWhenNoURIExists() {
        let uri = CUPSQueueDiscoveryManager.parseDeviceURI(
            "lpstat: Invalid destination name",
            queueName: "Missing_Queue"
        )

        XCTAssertNil(uri)
    }

    func testDeviceURIMatchingIgnoresHostCaseAndDefaultPort() {
        XCTAssertTrue(
            CUPSQueueDiscoveryManager.deviceURIsMatch(
                "ipp://Printer.Local/ipp/print",
                "ipp://printer.local:631/ipp/print"
            )
        )
        XCTAssertFalse(
            CUPSQueueDiscoveryManager.deviceURIsMatch(
                "ipp://printer.local:631/ipp/print",
                "ipp://printer.local:631/ipp/other"
            )
        )
    }

    func testDeviceURIMatchingIgnoresBonjourRootDotForIPPAndIPPS() {
        XCTAssertTrue(PrinterDeviceURI.matches(
            "ipp://Printer.Local.:631/ipp/print",
            "ipp://printer.local:631/ipp/print"
        ))
        XCTAssertTrue(PrinterDeviceURI.matches(
            "ipps://printer.local/ipp/print",
            "ipps://printer.local./ipp/print"
        ))
        for differentEndpoint in [
            "ipps://printer.local:631/ipp/print",
            "ipp://printer.local:8631/ipp/print",
            "ipp://printer.local:631/ipp/other",
            "ipp://other.local:631/ipp/print"
        ] {
            XCTAssertFalse(PrinterDeviceURI.matches(
                "ipp://printer.local.:631/ipp/print",
                differentEndpoint
            ), differentEndpoint)
        }
    }

    func testConfigurationStatusReportsMissingQueue() throws {
        let configuration = try makeConfiguration(
            displayName: "Desk Printer",
            queueName: "Desk_Printer",
            hostName: "printer.local"
        )

        let statuses = CUPSQueueDiscoveryManager.makeConfigurationStatuses(
            configurations: [configuration],
            queues: []
        )

        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(statuses.first?.queueExists, false)
        XCTAssertNil(statuses.first?.deviceURIMatches)
        XCTAssertNotNil(statuses.first?.issueDescription)
    }

    func testConfigurationStatusReportsDeviceURIMismatch() throws {
        let configuration = try makeConfiguration(
            displayName: "Desk Printer",
            queueName: "Desk_Printer",
            hostName: "printer.local"
        )
        let queue = makeQueue(
            name: "Desk_Printer",
            deviceURI: "ipp://other-printer.local:631/ipp/print"
        )

        let statuses = CUPSQueueDiscoveryManager.makeConfigurationStatuses(
            configurations: [configuration],
            queues: [queue]
        )

        XCTAssertEqual(statuses.first?.queueExists, true)
        XCTAssertEqual(statuses.first?.deviceURIMatches, false)
        XCTAssertNotNil(statuses.first?.issueDescription)
    }

    func testConfigurationStatusReportsMatchingQueue() throws {
        let configuration = try makeConfiguration(
            displayName: "Desk Printer",
            queueName: "Desk_Printer",
            hostName: "printer.local"
        )
        let queue = makeQueue(
            name: "Desk_Printer",
            deviceURI: "ipp://printer.local:631/ipp/print"
        )

        let statuses = CUPSQueueDiscoveryManager.makeConfigurationStatuses(
            configurations: [configuration],
            queues: [queue]
        )

        XCTAssertEqual(statuses.first?.queueExists, true)
        XCTAssertEqual(statuses.first?.deviceURIMatches, true)
        XCTAssertNil(statuses.first?.issueDescription)
    }

    private func makeConfiguration(
        displayName: String,
        queueName: String,
        hostName: String
    ) throws -> PrinterConfiguration {
        let endpoint = try ManualPrinterEndpoint.fromFields(
            hostName: hostName,
            portText: "631",
            resourcePath: "/ipp/print",
            isSecure: false
        )

        return PrinterConfiguration(
            id: UUID(),
            displayName: displayName,
            queueName: queueName,
            endpoint: endpoint,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    private func makeQueue(
        name: String,
        deviceURI: String?,
        inspectionFailed: Bool = false
    ) -> CUPSQueueSnapshot {
        CUPSQueueSnapshot(
            queueName: name,
            ownership: .appManaged,
            detail: "",
            deviceURI: deviceURI,
            isEnabled: true,
            isAcceptingRequests: true,
            ppdPath: "/etc/cups/ppd/\(name).ppd",
            ppdExists: true,
            ppdReadable: true,
            ppdManufacturer: "HP",
            ppdModelName: "HP Laser 10x Series",
            ppdNickName: "HP Laser 10x Series",
            cupsFilterPaths: [],
            missingFilterPaths: [],
            inspectionFailed: inspectionFailed,
            duplicateQueueNames: []
        )
    }
}
