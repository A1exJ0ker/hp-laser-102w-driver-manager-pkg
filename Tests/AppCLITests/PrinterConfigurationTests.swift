import XCTest
import Foundation

final class PrinterConfigurationTests: XCTestCase {
    func testSamePhysicalPrinterUsesUUIDAcrossQueueAddresses() throws {
        let uuid = UUID()
        func configuration(_ name: String, _ host: String, _ printerUUID: UUID?) throws -> PrinterConfiguration {
            PrinterConfiguration(
                id: UUID(), displayName: name, queueName: name,
                endpoint: try ManualPrinterEndpoint.fromAdvancedURI("ipp://\(host)/ipp/print"),
                createdAt: Date(), updatedAt: Date(), printerUUID: printerUUID
            )
        }
        let first = try configuration("First", "printer.local", uuid)
        XCTAssertTrue(first.refersToSamePrinter(as: try configuration("Second", "new.local", uuid)))
        XCTAssertFalse(first.refersToSamePrinter(as: try configuration("Third", "printer.local", UUID())))
        XCTAssertTrue(first.refersToSamePrinter(as: try configuration("Legacy", "printer.local.", nil)))
    }

    func testAdvancedURIUsesDefaultPortAndPath() throws {
        let endpoint = try ManualPrinterEndpoint.fromAdvancedURI(
            "ipps://printer.local"
        )

        XCTAssertEqual(endpoint.hostName, "printer.local")
        XCTAssertEqual(endpoint.port, 631)
        XCTAssertEqual(endpoint.resourcePath, "/ipp/print")
        XCTAssertTrue(endpoint.isSecure)
        XCTAssertEqual(
            endpoint.uriString,
            "ipps://printer.local:631/ipp/print"
        )
    }

    func testAdvancedURIRejectsCredentials() {
        XCTAssertThrowsError(
            try ManualPrinterEndpoint.fromAdvancedURI(
                "ipp://user:password@printer.local/ipp/print"
            )
        ) { error in
            XCTAssertEqual(
                error as? ManualPrinterInputError,
                .credentialsNotAllowed
            )
        }
    }

    func testQueueNameIsGeneratedFromDisplayName() {
        let queueName = PrinterConfiguration.makeQueueName(
            displayName: "HP Laser 102w",
            hostName: "printer.local",
            existingNames: []
        )

        XCTAssertEqual(queueName, "HP_Laser_102w")
    }

    func testQueueNameGenerationAvoidsCaseInsensitiveCollision() {
        let queueName = PrinterConfiguration.makeQueueName(
            displayName: "HP Laser 102w",
            hostName: "printer.local",
            existingNames: ["hp_laser_102w"]
        )

        XCTAssertEqual(queueName, "HP_Laser_102w_2")
    }

    func testQueueNameGenerationUsesFallbackForNonASCIIOnlyName() {
        let queueName = PrinterConfiguration.makeQueueName(
            displayName: "我的打印机",
            hostName: "printer.local",
            existingNames: []
        )

        XCTAssertEqual(queueName, "HP_Laser_102w")
    }

    func testQueueNameValidationRejectsUnsafeName() {
        XCTAssertThrowsError(
            try PrinterConfiguration.validatedQueueName("-bad queue")
        ) { error in
            XCTAssertEqual(
                error as? PrinterConfigurationError,
                .invalidQueueName
            )
        }
    }

    @MainActor
    func testStorePersistsEditsAndRemovesOnlyAppConfiguration() throws {
        let suiteName = "PrinterConfigurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(
            UserDefaults(suiteName: suiteName)
        )
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let endpoint = try ManualPrinterEndpoint.fromAdvancedURI(
            "ipp://printer.local:631/ipp/print"
        )
        let store = PrinterConfigurationStore(
            defaults: defaults,
            storageKey: "test-configurations"
        )

        let saved = try store.save(
            id: nil,
            displayName: "Office Printer",
            queueName: "",
            endpoint: endpoint
        )

        XCTAssertEqual(saved.queueName, "Office_Printer")

        let reloadedStore = PrinterConfigurationStore(
            defaults: defaults,
            storageKey: "test-configurations"
        )

        XCTAssertEqual(reloadedStore.configurations, [saved])

        let updated = try reloadedStore.save(
            id: saved.id,
            displayName: "Office Printer",
            queueName: "Office_Printer_Updated",
            endpoint: endpoint
        )

        XCTAssertEqual(updated.id, saved.id)
        XCTAssertEqual(updated.createdAt, saved.createdAt)
        XCTAssertEqual(updated.queueName, "Office_Printer_Updated")

        let finalStore = PrinterConfigurationStore(
            defaults: defaults,
            storageKey: "test-configurations"
        )

        XCTAssertEqual(finalStore.configurations, [updated])

        finalStore.remove(id: updated.id)

        let emptyStore = PrinterConfigurationStore(
            defaults: defaults,
            storageKey: "test-configurations"
        )

        XCTAssertTrue(emptyStore.configurations.isEmpty)
    }

    @MainActor
    func testStoreRejectsDuplicateQueueNameAcrossConfigurations() throws {
        let suiteName = "PrinterConfigurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(
            UserDefaults(suiteName: suiteName)
        )
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let endpoint = try ManualPrinterEndpoint.fromAdvancedURI(
            "ipp://printer.local:631/ipp/print"
        )
        let store = PrinterConfigurationStore(
            defaults: defaults,
            storageKey: "test-configurations"
        )

        try store.save(
            id: nil,
            displayName: "First Printer",
            queueName: "Shared_Queue",
            endpoint: endpoint
        )

        XCTAssertThrowsError(
            try store.save(
                id: nil,
                displayName: "Second Printer",
                queueName: "shared_queue",
                endpoint: endpoint
            )
        ) { error in
            XCTAssertEqual(
                error as? PrinterConfigurationError,
                .queueNameAlreadyUsed
            )
        }
    }

    func testChangeTokenIgnoresDiscoveryMetadataAndTimestamp() throws {
        let endpoint = try ManualPrinterEndpoint.fromAdvancedURI(
            "ipp://printer.local:631/ipp/print"
        )
        let configuration = PrinterConfiguration(
            id: UUID(),
            displayName: "Office Printer",
            queueName: "Office_Printer",
            endpoint: endpoint,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let rediscovered = PrinterConfiguration(
            id: configuration.id,
            displayName: configuration.displayName,
            queueName: configuration.queueName,
            endpoint: endpoint,
            createdAt: configuration.createdAt,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
            printerUUID: UUID()
        )

        XCTAssertEqual(configuration.changeToken, rediscovered.changeToken)
        XCTAssertNotEqual(
            configuration.changeToken,
            PrinterConfiguration(
                id: configuration.id,
                displayName: configuration.displayName,
                queueName: configuration.queueName,
                endpoint: try ManualPrinterEndpoint.fromAdvancedURI(
                    "ipp://other-printer.local:631/ipp/print"
                ),
                createdAt: configuration.createdAt,
                updatedAt: configuration.updatedAt
            ).changeToken
        )
    }

    @MainActor
    func testRememberPrinterUUIDKeepsSavedConfigurationIdentityStable() throws {
        let suiteName = "PrinterConfigurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let store = PrinterConfigurationStore(
            defaults: defaults,
            storageKey: "test-configurations"
        )
        let saved = try store.save(
            id: nil,
            displayName: "Office Printer",
            queueName: "",
            endpoint: try ManualPrinterEndpoint.fromAdvancedURI(
                "ipp://printer.local:631/ipp/print"
            )
        )
        let uuid = UUID()

        store.rememberPrinterUUID(uuid, for: saved)

        let updated = try XCTUnwrap(store.configuration(id: saved.id))
        XCTAssertEqual(updated.printerUUID, uuid)
        XCTAssertEqual(updated.updatedAt, saved.updatedAt)
        XCTAssertEqual(updated.changeToken, saved.changeToken)

        let reloaded = PrinterConfigurationStore(
            defaults: defaults,
            storageKey: "test-configurations"
        )
        XCTAssertEqual(reloaded.configuration(id: saved.id), updated)
        XCTAssertEqual(reloaded.configuration(id: saved.id)?.changeToken, saved.changeToken)
    }
}
