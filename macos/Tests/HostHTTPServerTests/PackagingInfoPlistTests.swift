import Foundation
import XCTest

final class PackagingInfoPlistTests: XCTestCase {
    // The GUI app probes peers over plain HTTP at tailnet CGNAT addresses (100.64.0.0/10),
    // which only NSAllowsArbitraryLoads permits. ATS ignores NSAllowsArbitraryLoads when any
    // of these keys is present, so probes fail with NSURLErrorDomain -1022.
    func testATSAllowsArbitraryLoadsWithoutOverridingKeys() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HostHTTPServerTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .appendingPathComponent("Packaging/Info.plist")
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any]
        )
        let ats = try XCTUnwrap(plist["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertEqual(ats["NSAllowsArbitraryLoads"] as? Bool, true)
        for key in ["NSAllowsLocalNetworking", "NSAllowsArbitraryLoadsInWebContent", "NSAllowsArbitraryLoadsForMedia"] {
            XCTAssertNil(ats[key], "\(key) makes ATS ignore NSAllowsArbitraryLoads")
        }
    }
}
