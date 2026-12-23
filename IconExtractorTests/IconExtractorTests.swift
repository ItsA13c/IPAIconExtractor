import UIKit
import XCTest
@testable import IconExtractor

final class IconExtractorTests: XCTestCase {
    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("IconTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testExtractsAllFullQualityIconsAndSavesNumberedPNGs() throws {
        let bundle = Bundle(for: IconExtractorTests.self)
        guard let ipaURL = bundle.url(forResource: "BasicIcons", withExtension: "ipa") else {
            XCTFail("BasicIcons.ipa missing from test bundle resources")
            return
        }

        let docs = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: docs) }

        // Pre-create stale files that must be cleaned up.
        FileManager.default.createFile(atPath: docs.appendingPathComponent("icon-99.png").path, contents: Data([0x00]))
        FileManager.default.createFile(atPath: docs.appendingPathComponent("keep-me.txt").path, contents: Data("hello".utf8))

        let result = try IconExtractorEngine.extract(from: ipaURL, documentsURL: docs)

        XCTAssertEqual(result.icons.count, 8, "Expected 8 unique full-quality icons, got \(result.icons.map { "\($0.pixelWidth)x\($0.pixelHeight) \($0.sourceLabel)" })")
        XCTAssertEqual(result.icons.map { $0.fileName }, (1...8).map { "icon-\($0).png" })
        XCTAssertEqual(result.icons.first?.pixelWidth, 1024)
        XCTAssertEqual(result.icons.last?.pixelWidth, 58)

        // Sorted largest to smallest.
        for pair in zip(result.icons, result.icons.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.0.pixelWidth, pair.1.pixelWidth)
        }

        // Every saved file is a valid square PNG in the target directory.
        for icon in result.icons {
            XCTAssertTrue(icon.fileURL.path.hasPrefix(docs.path + "/"))
            XCTAssertEqual(icon.fileURL.lastPathComponent, icon.fileName)
            let data = try Data(contentsOf: icon.fileURL)
            XCTAssertTrue(data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "Expected PNG magic bytes for \(icon.fileName)")
            let img = UIImage(contentsOfFile: icon.fileURL.path)
            XCTAssertNotNil(img)
            if let cg = img?.cgImage {
                XCTAssertEqual(cg.width, icon.pixelWidth)
                XCTAssertEqual(cg.height, icon.pixelHeight)
            }
        }

        let files = try FileManager.default.contentsOfDirectory(atPath: docs.path).sorted()
        var expected = (1...8).map { "icon-\($0).png" }
        expected.append("keep-me.txt")
        XCTAssertEqual(files, expected.sorted(), "Stale icon-99.png should be removed and non-icon files preserved")

        // All sizes we deliberately planted must be represented.
        let widths = Set(result.icons.map { $0.pixelWidth })
        XCTAssertEqual(widths, Set([1024, 512, 180, 120, 58]))
    }

    func testCorruptFileThrowsCleanError() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("fake.ipa")
        try Data("not a zip archive at all".utf8).write(to: fake)
        XCTAssertThrowsError(try IconExtractorEngine.extract(from: fake, documentsURL: dir))
    }

    func testAssetsCarExtractionWhenFixtureProvided() throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixtureDir = env["FIXTURE_DIR"] else {
            throw XCTSkip("FIXTURE_DIR not set; skipping compiled Assets.car fixture test")
        }
        let ipaURL = URL(fileURLWithPath: fixtureDir).appendingPathComponent("CarFixture.ipa")
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            XCTFail("CarFixture.ipa not found at \(ipaURL.path)")
            return
        }

        let docs = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: docs) }

        let result = try IconExtractorEngine.extract(from: ipaURL, documentsURL: docs)
        print("Assets.car extraction produced \(result.icons.count) icons: \(result.icons.map { "\($0.pixelWidth)px(\($0.sourceLabel))" })")
        XCTAssertGreaterThanOrEqual(result.icons.count, 2, "Expected multiple icon sizes from Assets.car alone")
        XCTAssertGreaterThanOrEqual(result.icons.map { $0.pixelWidth }.max() ?? 0, 120)
        for icon in result.icons {
            XCTAssertTrue(FileManager.default.fileExists(atPath: icon.fileURL.path))
            XCTAssertNotNil(UIImage(contentsOfFile: icon.fileURL.path))
        }
    }
}
