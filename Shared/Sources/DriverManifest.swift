import Foundation

struct DriverManifest: Decodable {

    let schemaVersion: Int
    let driver: Driver
    let filter: Filter
    let ppd: PPD
    let thirdParty: ThirdParty?

    struct ThirdParty: Decodable {
        let name: String
        let version: String
    }

    struct Driver: Decodable {
        let id: String
        let name: String
        let supportedModels: [String]
        let architecture: [String]
        let minimumMacOS: String

        private enum CodingKeys: String, CodingKey {
            case id
            case name
            case supportedModels = "supported_models"
            case architecture
            case minimumMacOS = "minimum_macos"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)

            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            supportedModels = try container.decode(
                [String].self,
                forKey: .supportedModels
            )
            architecture = try container.decode(
                [String].self,
                forKey: .architecture
            )
            minimumMacOS = try container.decode(
                String.self,
                forKey: .minimumMacOS
            )
        }
    }

    struct Filter: Decodable {
        let filename: String
        let path: String
        let format: String
        let architecture: String
        let sha256: String
        let installPath: String

        private enum CodingKeys: String, CodingKey {
            case filename
            case path
            case format
            case architecture
            case sha256
            case installPath = "install_path"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)

            filename = try container.decode(String.self, forKey: .filename)
            path = try container.decode(String.self, forKey: .path)
            format = try container.decode(String.self, forKey: .format)
            architecture = try container.decode(
                String.self,
                forKey: .architecture
            )
            sha256 = try container.decode(String.self, forKey: .sha256)
            installPath = try container.decode(
                String.self,
                forKey: .installPath
            )
        }
    }

    struct PPD: Decodable {
        let filename: String
        let path: String
        let sha256: String
        let cupsFilterPath: String

        private enum CodingKeys: String, CodingKey {
            case filename
            case path
            case sha256
            case cupsFilterPath = "cups_filter_path"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)

            filename = try container.decode(String.self, forKey: .filename)
            path = try container.decode(String.self, forKey: .path)
            sha256 = try container.decode(String.self, forKey: .sha256)
            cupsFilterPath = try container.decode(
                String.self,
                forKey: .cupsFilterPath
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case driver
        case filter
        case ppd
        case thirdParty = "third_party"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        schemaVersion = try container.decode(
            Int.self,
            forKey: .schemaVersion
        )
        driver = try container.decode(Driver.self, forKey: .driver)
        filter = try container.decode(Filter.self, forKey: .filter)
        ppd = try container.decode(PPD.self, forKey: .ppd)
        thirdParty = try container.decodeIfPresent(ThirdParty.self, forKey: .thirdParty)
    }
}
