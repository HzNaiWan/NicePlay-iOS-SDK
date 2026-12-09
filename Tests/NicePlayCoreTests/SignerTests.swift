import XCTest
@testable import NicePlayCore

final class SignerTests: XCTestCase {
    func testSHA256KnownVectors() {
        XCTAssertEqual(NPSigner.sha256Hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(NPSigner.sha256Hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(NPSigner.sha256Hex(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)), "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(NPSigner.sha256Hex(Data(repeating: 0x61, count: 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testHMACKnownVectors() {
        // RFC 4231 的测试用例 2 和 6（密钥超过一个分组）
        XCTAssertEqual(NPSigner.hex(NPSigner.hmacSHA256(key: Array("Jefe".utf8), message: Array("what do ya want for nothing?".utf8))),
                       "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        XCTAssertEqual(NPSigner.hex(NPSigner.hmacSHA256(key: [UInt8](repeating: 0xaa, count: 131), message: Array("Test Using Larger Than Block-Size Key - Hash Key First".utf8))),
                       "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
    }

    func testMatchesServerReferenceVector() {
        // 参照值由服务端联调脚本的 Python 实现算出，和 Android SDK 的测试用同一组
        let sign = NPSigner.sign(method: "post", path: "/sdk/client/v1/init", appId: "10001", timestamp: "1796669440570", nonce: "abcdef0123456789", body: Data("{}".utf8), key: "test-app-key")
        XCTAssertEqual(sign, "c41db6d67003ea3976fb0522bdf33686eca42412bd57d801e481224b4ed1513c")
    }
}
