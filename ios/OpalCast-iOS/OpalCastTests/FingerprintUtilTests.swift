import XCTest
@testable import OpalCast

final class FingerprintUtilTests: XCTestCase {
    func testNormalizeLowercasesAndStripsNonHex() {
        let raw = "AB:CD ef-12 34ZZ"
        XCTAssertEqual(FingerprintUtil.normalize(raw), "abcdef1234")
    }

    func testSha256KnownVector() {
        // "abc" 的 SHA-256
        let hex = FingerprintUtil.sha256Hex(of: Data("abc".utf8))
        XCTAssertEqual(hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testFormatShortGroups() {
        let hex = String(repeating: "a", count: 64)
        XCTAssertEqual(FingerprintUtil.formatShort(hex), "AAAA-AAAA-AAAA-AAAA")
    }

    func testMatchesFullPin() {
        let actual = String(repeating: "a", count: 64)
        XCTAssertTrue(FingerprintUtil.matches(actualFullHex: actual, expected: actual))
        XCTAssertFalse(FingerprintUtil.matches(actualFullHex: actual, expected: String(repeating: "b", count: 64)))
    }

    func testMatchesBonjourPrefix() {
        let actual = "0123456789abcdef" + String(repeating: "0", count: 48)
        XCTAssertTrue(FingerprintUtil.matches(actualFullHex: actual, expected: "0123456789abcdef"))
        XCTAssertTrue(FingerprintUtil.matches(actualFullHex: actual, expected: "0123456789ABCDEF"))
        XCTAssertFalse(FingerprintUtil.matches(actualFullHex: actual, expected: "0123456789abcde"))
    }
}
