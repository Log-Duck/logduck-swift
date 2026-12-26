import XCTest

@testable import LogDuck

#if os(iOS)
    import UIKit
#endif

final class HitPlatformTests: XCTestCase {
    func testNamesThePlatformTheTestsRunOn() {
        #if targetEnvironment(macCatalyst) || os(macOS)
            XCTAssertEqual(HitPlatform.current, "macos")
        #elseif os(iOS)
            let onIPad = MainActor.assumeIsolated { UIDevice.current.model.hasPrefix("iPad") }
            XCTAssertEqual(HitPlatform.current, onIPad ? "ipados" : "ios")
        #elseif os(tvOS)
            XCTAssertEqual(HitPlatform.current, "tvos")
        #elseif os(watchOS)
            XCTAssertEqual(HitPlatform.current, "watchos")
        #elseif os(visionOS)
            XCTAssertEqual(HitPlatform.current, "visionos")
        #else
            XCTAssertEqual(HitPlatform.current, "linux")
        #endif
    }

    func testTellsAnIPadFromAnIPhoneAndAMac() {
        XCTAssertEqual(HitPlatform.iOS(model: "iPhone17,1", onMac: false), "ios")
        XCTAssertEqual(HitPlatform.iOS(model: "iPod9,1", onMac: false), "ios")
        XCTAssertEqual(HitPlatform.iOS(model: "iPad16,3", onMac: false), "ipados")
        // An iPad app on an Apple silicon Mac reports an iPad model.
        XCTAssertEqual(HitPlatform.iOS(model: "iPad8,6", onMac: true), "macos")
    }
}
