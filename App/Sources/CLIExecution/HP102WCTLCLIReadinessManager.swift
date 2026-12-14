import Foundation
import Combine

@MainActor
final class HP102WCTLCLIReadinessManager: ObservableObject {
    @Published private(set) var readiness: HP102WCTLCLIReadiness

    private let locator: HP102WCTLLocating

    init(locator: HP102WCTLLocating = HP102WCTLDefaultLocator()) {
        self.locator = locator
        self.readiness = HP102WCTLCLIReadiness(status: locator.locate())
    }

    func refresh() {
        readiness = HP102WCTLCLIReadiness(status: locator.locate())
    }
}
