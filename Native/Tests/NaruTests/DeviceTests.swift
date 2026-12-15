import XCTest
@testable import Naru

final class DeviceTests: XCTestCase {
    func testPathAndAddressValidation() {
        XCTAssertTrue(DeviceTransport.safeRoot("/data/media/0/realdata"))
        XCTAssertFalse(DeviceTransport.safeRoot("/data/../secret"))
        XCTAssertFalse(DeviceTransport.safeRoot("/data/';touch"))
        XCTAssertFalse(DeviceTransport.safeName("../file"))
        XCTAssertTrue(DeviceTransport.safeName("2025-01-01--12-34-56--0"))
        XCTAssertTrue(DeviceTransport.safeAddress("comma-user@device.local"))
        XCTAssertFalse(DeviceTransport.safeAddress("-oProxyCommand=bad"))
        XCTAssertFalse(DeviceTransport.safeAddress("device;whoami"))
    }
    func testSSHCommandKeepsHostVerification() throws {
        let ep = DeviceEndpoint(kind: .ssh, address: "my-device", detail: "")
        let (url, args) = try DeviceTransport.command(ep, script: "printf test")
        XCTAssertEqual(url.path, "/usr/bin/ssh")
        XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertEqual(args.suffix(2), ["my-device", "printf test"])
    }
    func testLiteralSSHProfilesOnly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try "Host alpha beta\nHost *.example !blocked\n  HostName localhost\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(DeviceTransport.sshProfiles(config: url), ["alpha", "beta"])
    }
    func testCancelledCommandDoesNotStart() {
        let token = DeviceCancellation()
        token.cancel()
        XCTAssertThrowsError(try DeviceTransport.output(URL(fileURLWithPath: "/usr/bin/true"), [], cancel: token))
    }
    func testRouteGroupingRejectsUnrelatedPaths() {
        let root = "/data/media/0/realdata"
        let listing = [
            root + "/route-a--0", root + "/route-a--1", root + "/route-b--0",
            root + "/route-c--x", "/other/route-d--0", root + "/../route-e--0"
        ].joined(separator: "\n")
        let routes = DeviceTransport.parseRoutes(listing, root: root)
        XCTAssertEqual(routes.map(\.name), ["route-a", "route-b"])
        XCTAssertEqual(routes.first?.segments, ["route-a--0", "route-a--1"])
    }
    func testHashKnownValue() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        XCTAssertEqual(try DeviceTransport.hash(url, cancel: DeviceCancellation()),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
