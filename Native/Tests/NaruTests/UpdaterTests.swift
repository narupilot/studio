import XCTest
@testable import Naru

final class UpdaterTests: XCTestCase {
    private func release(_ tag: String, prerelease: Bool = true, draft: Bool = false) -> UpdateRelease {
        let base = "https://github.com/narupilot/studio/releases/download/" + tag + "/"
        return UpdateRelease(tag_name: tag, prerelease: prerelease, draft: draft, assets: [
            UpdateAsset(name: "naru-studio.zip", size: 123, browser_download_url: URL(string: base + "naru-studio.zip")!),
            UpdateAsset(name: "SHA256SUMS", size: 80, browser_download_url: URL(string: base + "SHA256SUMS")!)
        ])
    }
    func testNewestPreviewUsesNumericRunID() {
        let found = UpdateService.newest([release("preview-9"), release("preview-100"),
            release("preview-200", prerelease: false), release("preview-300", draft: true), release("preview-no")])
        XCTAssertEqual(found?.runID, 100)
        XCTAssertNil(UpdateService.newest([release("preview-0"), release("m1-preview-50")]))
    }
    func testAssetURLMustMatchRepositoryTagAndFilename() {
        let r = release("preview-42")
        XCTAssertTrue(UpdateService.validAsset(r.zip!, tag: r.tag_name))
        XCTAssertFalse(UpdateService.validAsset(r.zip!, tag: "preview-43"))
        let bad = UpdateAsset(name: "naru-studio.zip", size: 1,
            browser_download_url: URL(string: "https://github.com.evil.example/narupilot/studio/releases/download/preview-42/naru-studio.zip")!)
        XCTAssertFalse(UpdateService.validAsset(bad, tag: r.tag_name))
        XCTAssertFalse(UpdateRedirects.allowed(URL(string: "http://github.com/file")!))
        XCTAssertFalse(UpdateRedirects.allowed(URL(string: "https://github.com@evil.example/file")!))
    }
    func testChecksumRequiresOneExactFilename() throws {
        let hash = String(repeating: "a", count: 64)
        XCTAssertEqual(try UpdateService.checksum(hash + "  naru-studio.zip\n"), hash)
        XCTAssertEqual(try UpdateService.checksum(hash.uppercased() + " *naru-studio.zip"), hash)
        XCTAssertThrowsError(try UpdateService.checksum(hash + "  other.zip"))
        XCTAssertThrowsError(try UpdateService.checksum(hash + "  naru-studio.zip\n" + hash + "  naru-studio.zip"))
    }
    func testHashAndInvalidZIP() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        XCTAssertEqual(try UpdateService.sha256(url), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertThrowsError(try UpdateService.verifyZIP(url))
    }
}
