import XCTest
import Foundation
import Darwin

/// Pure-logic unit tests for the IPP codec. Every input is `Data` or `Error`;
/// no `URLSession` is created and no network request is performed.
final class IPPProtocolCodecTests: XCTestCase {

    // MARK: - Byte builders (independent of production code)

    /// 8-byte IPP header: version 1.1, request-id 1, configurable status.
    private func header(status: UInt16 = 0x0000) -> [UInt8] {
        return [
            0x01, 0x01,
            UInt8((status >> 8) & 0xff), UInt8(status & 0xff),
            0x00, 0x00, 0x00, 0x01
        ]
    }

    /// Encodes one attribute with an independently supplied (hard-coded) name
    /// length, so a regression in the production length computation is caught.
    private func encodedAttribute(
        tag: UInt8,
        name: String,
        nameLength: UInt16,
        value: String,
        valueLength: UInt16
    ) -> [UInt8] {
        var bytes: [UInt8] = [
            tag,
            UInt8((nameLength >> 8) & 0xff), UInt8(nameLength & 0xff)
        ]
        bytes.append(contentsOf: Array(name.utf8))
        bytes.append(UInt8((valueLength >> 8) & 0xff))
        bytes.append(UInt8(valueLength & 0xff))
        bytes.append(contentsOf: Array(value.utf8))
        return bytes
    }

    private func attribute(
        tag: UInt8,
        name: String,
        value: [UInt8]
    ) -> [UInt8] {
        let nameBytes = Array(name.utf8)
        var bytes: [UInt8] = [
            tag,
            UInt8((nameBytes.count >> 8) & 0xff),
            UInt8(nameBytes.count & 0xff)
        ]
        bytes.append(contentsOf: nameBytes)
        bytes.append(UInt8((value.count >> 8) & 0xff))
        bytes.append(UInt8(value.count & 0xff))
        bytes.append(contentsOf: value)
        return bytes
    }

    private func textAttribute(
        tag: UInt8 = 0x44,
        name: String,
        value: String
    ) -> [UInt8] {
        return attribute(tag: tag, name: name, value: Array(value.utf8))
    }

    private func response(
        status: UInt16 = 0x0000,
        group: UInt8 = 0x01,
        attributes: [[UInt8]]
    ) -> Data {
        var bytes = header(status: status)
        bytes.append(group)
        for item in attributes {
            bytes.append(contentsOf: item)
        }
        bytes.append(0x03)
        return Data(bytes)
    }

    private func assertIPPClientError(
        _ expected: IPPPrinterClientError,
        in data: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try IPPProtocolCodec.parseResponse(data),
            file: file,
            line: line
        ) { error in
            guard let actual = error as? IPPPrinterClientError else {
                XCTFail("unexpected error type: \(error)", file: file, line: line)
                return
            }
            switch (expected, actual) {
            case (.invalidIPPResponse, .invalidIPPResponse),
                 (.invalidEndpoint, .invalidEndpoint),
                 (.invalidHTTPResponse, .invalidHTTPResponse),
                 (.missingAttributes, .missingAttributes):
                break
            case (.httpStatus(let a), .httpStatus(let b)) where a == b:
                break
            case (.ippStatus(let a), .ippStatus(let b)) where a == b:
                break
            default:
                XCTFail(
                    "expected \(expected), got \(actual)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. makeRequest binary structure

    func testMakeRequestProducesExactIPPByteLayout() {
        let uri = "ipp://printer.local:631/ipp/print"
        let data = IPPProtocolCodec.makeRequest(printerURI: uri)
        let bytes = [UInt8](data)

        // Fixed header: IPP/1.1, Get-Printer-Attributes, request-id 1 (big endian).
        XCTAssertEqual(
            Array(bytes.prefix(8)),
            [0x01, 0x01, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x01]
        )
        // Operation attributes group delimiter.
        XCTAssertEqual(bytes[8], 0x01)
        // End-of-attributes delimiter.
        XCTAssertEqual(bytes.last, 0x03)

        let expected: [UInt8] =
            [0x01, 0x01, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x01, 0x01]
            + encodedAttribute(
                tag: 0x47,
                name: "attributes-charset",
                nameLength: 18,
                value: "utf-8",
                valueLength: 5
            )
            + encodedAttribute(
                tag: 0x48,
                name: "attributes-natural-language",
                nameLength: 27,
                value: "en",
                valueLength: 2
            )
            + encodedAttribute(
                tag: 0x45,
                name: "printer-uri",
                nameLength: 11,
                value: uri,
                valueLength: 33
            )
            + encodedAttribute(
                tag: 0x44,
                name: "requested-attributes",
                nameLength: 20,
                value: "printer-make-and-model",
                valueLength: 22
            )
            // Continuations: empty name, values in the required order.
            + encodedAttribute(
                tag: 0x44, name: "", nameLength: 0,
                value: "printer-name", valueLength: 12
            )
            + encodedAttribute(
                tag: 0x44, name: "", nameLength: 0,
                value: "printer-state", valueLength: 13
            )
            + encodedAttribute(
                tag: 0x44, name: "", nameLength: 0,
                value: "printer-state-reasons", valueLength: 21
            )
            + encodedAttribute(
                tag: 0x44, name: "", nameLength: 0,
                value: "ipp-versions-supported", valueLength: 22
            )
            + encodedAttribute(
                tag: 0x44, name: "", nameLength: 0,
                value: "document-format-supported", valueLength: 25
            )
            + encodedAttribute(
                tag: 0x44, name: "", nameLength: 0,
                value: "printer-uri-supported", valueLength: 21
            )
            + encodedAttribute(
                tag: 0x44, name: "", nameLength: 0,
                value: "printer-uuid", valueLength: 12
            )
            + [0x03]

        XCTAssertEqual(bytes, expected)
        XCTAssertEqual(data.count, 329)
    }

    func testMakeRequestEmbedsDifferentURIsVerbatim() {
        let data = IPPProtocolCodec.makeRequest(
            printerURI: "ipps:// Printer /ipp/print"
        )
        let uriBytes = Array("ipps:// Printer /ipp/print".utf8)
        let bytes = [UInt8](data)

        // Header + group + charset attr (1+2+18+2+5) + language attr
        // (1+2+27+2+2) + printer-uri tag/nameLen (3) + printer-uri name (11)
        // + printer-uri valueLen (2).
        let valueStart = 8 + 1 + (1 + 2 + 18 + 2 + 5) + (1 + 2 + 27 + 2 + 2) + 3 + 11 + 2
        XCTAssertEqual(Array(bytes[valueStart..<(valueStart + uriBytes.count)]), uriBytes)
    }

    // MARK: - 2. parseResponse happy path and multi-value handling

    func testParseResponseDecodesAllPrinterAttributes() throws {
        let data = response(attributes: [
            textAttribute(tag: 0x47, name: "attributes-charset", value: "utf-8"),
            textAttribute(name: "printer-make-and-model", value: "  HP Laser 102w  "),
            textAttribute(name: "printer-name", value: " 102w printer \n"),
            textAttribute(tag: 0x45, name: "printer-uuid", value: "urn:uuid:033adfa0-45d2-4b1b-b25e-99a78f49e90c"),
            attribute(tag: 0x21, name: "printer-state", value: [0, 0, 0, 3]),
            textAttribute(name: "ipp-versions-supported", value: "1.1"),
            // empty-name continuation appends to the previous attribute
            textAttribute(name: "", value: "2.0")
        ])

        let result = try IPPProtocolCodec.parseResponse(data)
        XCTAssertEqual(result.makeAndModel, "HP Laser 102w")
        XCTAssertEqual(result.printerName, "102w printer")
        XCTAssertEqual(result.printerUUID?.uuidString.lowercased(), "033adfa0-45d2-4b1b-b25e-99a78f49e90c")
        XCTAssertEqual(result.printerState, "空闲")
        XCTAssertEqual(result.ippVersions, ["1.1", "2.0"])
        XCTAssertTrue(result.documentFormats.isEmpty)
    }

    func testParseResponseGroupDelimiterResetsContinuationName() throws {
        var bytes = header()
        bytes.append(0x01)
        bytes.append(contentsOf: textAttribute(name: "ipp-versions-supported", value: "1.1"))
        bytes.append(contentsOf: textAttribute(name: "", value: "2.0"))
        // New group: an empty-name attribute must be ignored, not appended.
        bytes.append(0x02)
        bytes.append(contentsOf: textAttribute(name: "", value: "3.0"))
        bytes.append(contentsOf: textAttribute(name: "printer-name", value: "printer"))
        bytes.append(0x03)

        let result = try IPPProtocolCodec.parseResponse(Data(bytes))
        XCTAssertEqual(result.ippVersions, ["1.1", "2.0"])
        XCTAssertEqual(result.printerName, "printer")
    }

    func testParseResponseKeepsDocumentFormatsInValueOrder() throws {
        let data = response(attributes: [
            textAttribute(name: "document-format-supported", value: "application/ipp"),
            textAttribute(name: "", value: "application/postscript"),
            textAttribute(name: "", value: "image/urf"),
            textAttribute(name: "ipp-versions-supported", value: "1.1")
        ])

        let result = try IPPProtocolCodec.parseResponse(data)
        XCTAssertEqual(
            result.documentFormats,
            ["application/ipp", "application/postscript", "image/urf"]
        )
    }

    // MARK: - 3. parseResponse error branches

    func testParseResponseRejectsIPPStatusAtOrAbove0x0100() {
        let data = response(
            status: 0x0407,
            attributes: [textAttribute(name: "printer-name", value: "p")]
        )
        assertIPPClientError(.ippStatus(0x0407), in: data)
    }

    func testParseResponseRejectsTruncatedHeader() {
        assertIPPClientError(.invalidIPPResponse, in: Data([0x01, 0x01, 0x00]))
    }

    func testParseResponseRejectsNameLengthOverflow() {
        var bytes = header()
        bytes.append(0x01)
        // tag 0x44, nameLength 0xffff but only one following byte.
        bytes.append(contentsOf: [0x44, 0xff, 0xff, 0x41])
        assertIPPClientError(.invalidIPPResponse, in: Data(bytes))
    }

    func testParseResponseRejectsValueLengthOverflow() {
        var bytes = header()
        bytes.append(0x01)
        bytes.append(contentsOf: [0x44, 0x00, 0x01, 0x61, 0xff, 0xff])
        assertIPPClientError(.invalidIPPResponse, in: Data(bytes))
    }

    func testParseResponseRejectsResponseWithoutRecognizedAttributes() {
        let data = response(attributes: [
            textAttribute(name: "unknown-attribute", value: "value")
        ])
        assertIPPClientError(.missingAttributes, in: data)
    }

    func testParseResponseSkipsEndOfAttributesAndTrailingBytes() throws {
        var bytes = header()
        bytes.append(0x01)
        bytes.append(contentsOf: textAttribute(name: "printer-name", value: "p"))
        bytes.append(0x03)
        bytes.append(contentsOf: [0x44, 0xff, 0xff])

        let result = try IPPProtocolCodec.parseResponse(Data(bytes))
        XCTAssertEqual(result.printerName, "p")
    }

    // MARK: - 4. parseResponse value decoding by tag

    func testParseResponseDecodesAllTextTagsAndTrimsWhitespace() throws {
        let textTags: [UInt8] = [0x41, 0x42, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49]
        for tag in textTags {
            let data = response(attributes: [
                textAttribute(tag: tag, name: "printer-name", value: " \tHP 102w \n")
            ])
            let result = try IPPProtocolCodec.parseResponse(data)
            XCTAssertEqual(
                result.printerName,
                "HP 102w",
                "text tag 0x\(String(tag, radix: 16)) was not trimmed correctly"
            )
        }
    }

    func testParseResponseDecodesFourByteIntegersBigEndian() throws {
        let data = response(attributes: [
            attribute(tag: 0x23, name: "printer-state", value: [0, 0, 0, 3]),
            textAttribute(name: "printer-name", value: "p")
        ])
        let result = try IPPProtocolCodec.parseResponse(data)
        XCTAssertEqual(result.printerState, "空闲")
    }

    func testParseResponseSkipsIntegersWhoseLengthIsNotFour() throws {
        let data = response(attributes: [
            attribute(tag: 0x21, name: "printer-state", value: [0, 3]),
            textAttribute(name: "printer-name", value: "p")
        ])
        let result = try IPPProtocolCodec.parseResponse(data)
        XCTAssertNil(result.printerState)
        XCTAssertEqual(result.printerName, "p")
    }

    func testParseResponseDecodesBooleanValues() throws {
        let falseData = response(attributes: [
            attribute(tag: 0x22, name: "printer-state", value: [0x00])
        ])
        let trueData = response(attributes: [
            attribute(tag: 0x22, name: "printer-state", value: [0x01])
        ])

        XCTAssertEqual(
            try IPPProtocolCodec.parseResponse(falseData).printerState,
            "状态代码 false"
        )
        XCTAssertEqual(
            try IPPProtocolCodec.parseResponse(trueData).printerState,
            "状态代码 true"
        )
    }

    func testParseResponseSkipsUnknownTags() throws {
        let data = response(attributes: [
            textAttribute(tag: 0x10, name: "printer-name", value: "WRONG"),
            textAttribute(name: "printer-name", value: "CORRECT")
        ])
        let result = try IPPProtocolCodec.parseResponse(data)
        XCTAssertEqual(result.printerName, "CORRECT")
    }

    func testParseResponseMapsEveryPrinterState() throws {
        let cases: [(String, String)] = [
            ("3", "空闲"),
            ("4", "正在处理"),
            ("5", "已停止"),
            ("9", "状态代码 9")
        ]
        for (raw, expected) in cases {
            let data = response(attributes: [
                attribute(
                    tag: 0x21,
                    name: "printer-state",
                    value: [0, 0, 0, UInt8(raw) ?? 0]
                )
            ])
            let result = try IPPProtocolCodec.parseResponse(data)
            XCTAssertEqual(result.printerState, expected)
        }
    }

    // MARK: - 5. isTargetModel normalization

    func testIsTargetModelNormalizesWhitespaceAndCase() {
        let accepted = [
            "HP Laser 102w",
            "  hp   laser   102w  ",
            "HP Laser 102W"
        ]
        for model in accepted {
            XCTAssertTrue(
                IPPProtocolCodec.isTargetModel(model),
                "expected target model: \(model)"
            )
        }
    }

    func testIsTargetModelRejectsOtherModels() {
        let rejected = [
            "HP LaserJet 102w",
            "HP Laser 102w Pro",
            ""
        ]
        for model in rejected {
            XCTAssertFalse(
                IPPProtocolCodec.isTargetModel(model),
                "unexpectedly accepted model: \(model)"
            )
        }
    }

    // MARK: - 6. connectionState classification

    func testConnectionStateMapsIPPClientErrors() {
        let cases: [(IPPPrinterClientError, PrinterConnectionState)] = [
            (.httpStatus(401), .ippUnavailableOrPathInvalid("HTTP 401，设备要求认证或拒绝访问")),
            (.httpStatus(404), .ippUnavailableOrPathInvalid("HTTP 404，目标路径不存在或未提供该 IPP 操作")),
            (.httpStatus(426), .ippUnavailableOrPathInvalid("HTTP 426，设备不支持当前协议或请求")),
            (.httpStatus(500), .responseAbnormal("HTTP 500")),
            (.ippStatus(0x0406), .ippUnavailableOrPathInvalid("IPP 状态 0x406，资源不存在或已失效")),
            (.ippStatus(0x0407), .ippUnavailableOrPathInvalid("IPP 状态 0x407，资源不存在或已失效")),
            (.ippStatus(0x040a), .ippUnavailableOrPathInvalid("IPP 状态 0x40a，设备不支持 URI 方案或该操作")),
            (.ippStatus(0x0500), .responseAbnormal("IPP 状态 0x500")),
            (.invalidIPPResponse, .responseAbnormal("设备返回的 IPP 数据格式无效")),
            (.invalidHTTPResponse, .responseAbnormal("设备没有返回有效的 HTTP 响应")),
            (.invalidEndpoint, .ippUnavailableOrPathInvalid("打印机地址或 IPP 路径无效")),
            (.missingAttributes, .modelMissing)
        ]

        for (error, expected) in cases {
            XCTAssertEqual(
                IPPProtocolCodec.connectionState(for: error, port: 631),
                expected,
                "error: \(error)"
            )
        }
    }

    func testConnectionStateMapsURLErrors() {
        let cannotConnect = URLError(.cannotConnectToHost)
        let certificateFailure = URLError(.serverCertificateUntrusted)
        let badURL = URLError(.badURL)
        let plain = NSError(
            domain: "TestDomain",
            code: 7,
            userInfo: [NSLocalizedDescriptionKey: "plain failure"]
        )

        let cases: [(Error, PrinterConnectionState)] = [
            (URLError(.cannotFindHost), .networkUnavailable("无法解析打印机主机名")),
            (URLError(.dnsLookupFailed), .networkUnavailable("无法解析打印机主机名")),
            (URLError(.timedOut), .networkUnavailable("连接超时，打印机未响应")),
            (cannotConnect, .portUnavailable("端口 631 拒绝连接或服务未监听")),
            (certificateFailure, .secureConnectionFailed(certificateFailure.localizedDescription)),
            (badURL, .ippUnavailableOrPathInvalid("URL 或协议不受支持")),
            (plain, .networkUnavailable("plain failure"))
        ]

        for (error, expected) in cases {
            XCTAssertEqual(
                IPPProtocolCodec.connectionState(for: error, port: 631),
                expected
            )
        }
    }

    func testConnectionStateUsesUnderlyingPOSIXCodeForCannotConnect() {
        let unreachable = NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(ENETUNREACH),
            userInfo: nil
        )
        let error = URLError(
            .cannotConnectToHost,
            userInfo: [NSUnderlyingErrorKey: unreachable]
        )

        XCTAssertEqual(
            IPPProtocolCodec.underlyingPOSIXCode(for: error),
            ENETUNREACH
        )
        XCTAssertEqual(
            IPPProtocolCodec.connectionState(for: error, port: 631),
            .networkUnavailable("网络或主机不可达")
        )
    }

    func testConnectionStateIgnoresNonPOSIXUnderlyingError() {
        let underlying = NSError(domain: "OtherDomain", code: 1, userInfo: nil)
        let error = URLError(
            .cannotConnectToHost,
            userInfo: [NSUnderlyingErrorKey: underlying]
        )

        XCTAssertNil(IPPProtocolCodec.underlyingPOSIXCode(for: error))
        XCTAssertEqual(
            IPPProtocolCodec.connectionState(for: error, port: 9100),
            .portUnavailable("端口 9100 拒绝连接或服务未监听")
        )
    }
}
