import Foundation
import XCTest
@testable import NicePlayCore

final class PreferenceLanguageTests: XCTestCase {
    func testLegacyRegionMappingDoesNotOverrideDisplayLanguage() {
        let regions = ["TW": "zh-Hant", "HK": "zh-Hant", "MO": "zh-Hant", "CN": "zh-Hans",
                       "SG": "en", "JP": "ja", "KR": "ko", "TH": "th", "VN": "vi",
                       "ID": "id", "AE": "ar", "EG": "ar", "SA": "ar", "FR": "en", "UNKNOWN": "en"]
        for (region, language) in regions {
            XCTAssertEqual(NPLanguage.privacyLanguage(region), language, region)
        }
        XCTAssertEqual(NPLanguage.privacyLanguage(nil), "en")
        let regular = NPLanguage { ["zh-CN"] }
        XCTAssertEqual(NPLanguage.privacyLanguage("US"), "en")
        XCTAssertEqual(regular.tableKey, "zh-Hans")
        regular.setLanguage("ko")
        XCTAssertEqual(NPLanguage.privacyLanguage("TW"), "zh-Hant")
        XCTAssertEqual(regular.tableKey, "ko")
    }
}
