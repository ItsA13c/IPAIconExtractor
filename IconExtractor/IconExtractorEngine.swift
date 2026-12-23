import CryptoKit
import Foundation
import UIKit

struct ExtractedIcon: Identifiable, Sendable {
    let id: Int
    let fileName: String
    let fileURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let sourceLabel: String
}

struct IconExtractionResult: Sendable {
    let sourceName: String
    let documentsURL: URL
    let icons: [ExtractedIcon]
}

enum IconExtractorError: LocalizedError {
    case noAppBundle
    case noIconsFound
    case cannotReadInfoPlist

    var errorDescription: String? {
        switch self {
        case .noAppBundle:
            return "No Payload/*.app bundle found. Please choose a valid .ipa file."
        case .noIconsFound:
            return "No app icons could be found in this IPA."
        case .cannotReadInfoPlist:
            return "Could not read the app's Info.plist."
        }
    }
}

enum IconExtractorEngine {
    private static let iconFilenamePattern = try? NSRegularExpression(
        pattern: #"^(appicon[0-9a-z@~._-]*|icon([-.@~][0-9a-z@~._-]+)?|itunesartwork[0-9a-z@~._-]*)\.png$"#,
        options: [.caseInsensitive]
    )

    private struct Candidate {
        let pngData: Data
        let width: Int
        let height: Int
        let label: String
    }

    static func extract(from ipaURL: URL, documentsURL: URL? = nil) throws -> IconExtractionResult {
        let accessing = ipaURL.startAccessingSecurityScopedResource()
        defer { if accessing { ipaURL.stopAccessingSecurityScopedResource() } }

        let zip = try ZipReader(url: ipaURL)

        // Locate top-level Payload/<Name>.app/ bundles.
        var appPrefixes = Set<String>()
        for entry in zip.entries where !entry.isDirectory {
            guard entry.path.hasPrefix("Payload/") else { continue }
            let rest = String(entry.path.dropFirst("Payload/".count))
            if let range = rest.range(of: ".app/") {
                if !rest[..<range.lowerBound].contains("/") {
                    appPrefixes.insert("Payload/" + String(rest[..<range.upperBound]))
                }
            }
        }
        guard !appPrefixes.isEmpty else { throw IconExtractorError.noAppBundle }

        let sortedPrefixes = appPrefixes.sorted { $0.count < $1.count }
        let fm = FileManager.default

        var candidates: [Candidate] = []
        var seenHashes = Set<Data>()

        func addImage(_ image: UIImage?, label: String, minDimension: Int) {
            guard let image = image else { return }
            var cg = image.cgImage
            if cg == nil, let png = image.pngData(), let decoded = UIImage(data: png) {
                cg = decoded.cgImage
            }
            guard let bitmap = cg else { return }
            let w = bitmap.width
            let h = bitmap.height
            guard w > 0, w == h, w >= minDimension else { return }
            autoreleasepool {
                guard let pngData = image.pngData() else { return }
                let digest = Data(SHA256.hash(data: pngData))
                if seenHashes.insert(digest).inserted {
                    candidates.append(Candidate(pngData: pngData, width: w, height: h, label: label))
                }
            }
        }

        for appPrefix in sortedPrefixes {
            var assetNames = Set<String>()
            var declaredStems = Set<String>()

            // Parse Info.plist (binary or XML) for declared icon files and asset names.
            let infoPath = appPrefix + "Info.plist"
            if let infoEntry = zip.entries.first(where: { $0.path == infoPath }),
               let infoData = try? zip.data(for: infoEntry, maxBytes: 16 * 1024 * 1024),
               let plist = try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any] {
                collectIconMetadata(from: plist, assetNames: &assetNames, declaredStems: &declaredStems)
            }

            // 1. Loose icon PNGs at root of .app + iTunesArtwork at IPA root.
            for entry in zip.entries where !entry.isDirectory {
                if !entry.path.contains("/") {
                    if entry.path == "iTunesArtwork" || entry.path.hasPrefix("iTunesArtwork@") {
                        if let data = try? zip.data(for: entry, maxBytes: 64 * 1024 * 1024) {
                            addImage(UIImage(data: data), label: entry.path, minDimension: 100)
                        }
                    }
                    continue
                }
                guard entry.path.hasPrefix(appPrefix) else { continue }
                let rel = String(entry.path.dropFirst(appPrefix.count))
                guard !rel.contains("/") else { continue }

                let lower = rel.lowercased()
                if lower == "itunesartwork" || lower.hasPrefix("itunesartwork@") {
                    if let data = try? zip.data(for: entry, maxBytes: 64 * 1024 * 1024) {
                        addImage(UIImage(data: data), label: rel, minDimension: 100)
                    }
                    continue
                }

                guard lower.hasSuffix(".png") else { continue }
                let stem = normalizedIconStem(rel)
                if declaredStems.contains(stem) || isIconFilename(rel) {
                    if let data = try? zip.data(for: entry, maxBytes: 64 * 1024 * 1024) {
                        let label = String(rel.dropLast(4))
                        addImage(UIImage(data: data), label: label, minDimension: 20)
                    }
                }
            }

            // 2. Assets.car (compiled asset catalog) decoded directly in pure Swift.
            let carPath = appPrefix + "Assets.car"
            if let carEntry = zip.entries.first(where: { $0.path == carPath }),
               let carData = try? zip.data(for: carEntry, maxBytes: 512 * 1024 * 1024) {
                var iconAssetSet = Set(assetNames.map { $0.lowercased() })
                iconAssetSet.insert("appicon")

                CarReader.enumerateRenditions(
                    in: carData,
                    shouldDecode: { meta -> Bool in
                        // Standalone image renditions only (skip sprite-atlas thumbnails, packed refs, multisize stubs).
                        guard meta.width > 0, meta.width == meta.height, meta.width >= 20 else { return false }
                        guard meta.layout >= 10 && meta.layout <= 50 else { return false }

                        let assetMatches = meta.assetNames.contains { name in
                            let lower = name.lowercased()
                            return iconAssetSet.contains(lower) || lower.contains("icon")
                        }
                        if assetMatches { return true }
                        if isIconFilename(meta.renditionName) { return true }
                        if meta.assetNames.isEmpty, meta.renditionName.lowercased().contains("icon") { return true }
                        return false
                    },
                    emit: { meta, image in
                        let label = meta.assetNames.first ?? meta.renditionName
                        addImage(image, label: label, minDimension: 20)
                    }
                )
            }
        }

        guard !candidates.isEmpty else { throw IconExtractorError.noIconsFound }

        candidates.sort { lhs, rhs in
            if lhs.width != rhs.width { return lhs.width > rhs.width }
            return lhs.label.localizedStandardCompare(rhs.label) == .orderedAscending
        }

        let targetDocs = documentsURL ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try fm.createDirectory(at: targetDocs, withIntermediateDirectories: true)

        // Remove stale icon-<n>.png files from earlier extractions.
        if let existing = try? fm.contentsOfDirectory(at: targetDocs, includingPropertiesForKeys: nil) {
            for url in existing {
                let name = url.lastPathComponent
                if name.hasPrefix("icon-") && name.hasSuffix(".png") {
                    let numberPart = String(name.dropFirst(5).dropLast(4))
                    if !numberPart.isEmpty && numberPart.allSatisfy({ $0.isNumber }) {
                        try? fm.removeItem(at: url)
                    }
                }
            }
        }

        var saved: [ExtractedIcon] = []
        saved.reserveCapacity(candidates.count)
        for (index, item) in candidates.enumerated() {
            let n = index + 1
            let fileName = "icon-\(n).png"
            let fileURL = targetDocs.appendingPathComponent(fileName, isDirectory: false)
            try item.pngData.write(to: fileURL, options: .atomic)
            saved.append(
                ExtractedIcon(
                    id: n,
                    fileName: fileName,
                    fileURL: fileURL,
                    pixelWidth: item.width,
                    pixelHeight: item.height,
                    sourceLabel: item.label
                )
            )
        }

        return IconExtractionResult(
            sourceName: ipaURL.deletingPathExtension().lastPathComponent,
            documentsURL: targetDocs,
            icons: saved
        )
    }

    private static func collectIconMetadata(
        from dict: [String: Any],
        assetNames: inout Set<String>,
        declaredStems: inout Set<String>
    ) {
        if let name = dict["CFBundleIconName"] as? String {
            assetNames.insert(name)
            assetNames.insert(normalizedIconStem(name))
        }
        if let files = dict["CFBundleIconFiles"] as? [String] {
            for file in files {
                declaredStems.insert(normalizedIconStem(file))
                let noExt = file.lowercased().hasSuffix(".png") ? String(file.dropLast(4)) : file
                assetNames.insert(noExt)
                assetNames.insert(normalizedIconStem(noExt))
            }
        }
        if let alternates = dict["CFBundleAlternateIcons"] as? [String: Any] {
            for altName in alternates.keys {
                assetNames.insert(altName)
            }
        }
        for value in dict.values {
            if let sub = value as? [String: Any] {
                collectIconMetadata(from: sub, assetNames: &assetNames, declaredStems: &declaredStems)
            } else if let array = value as? [[String: Any]] {
                for item in array {
                    collectIconMetadata(from: item, assetNames: &assetNames, declaredStems: &declaredStems)
                }
            }
        }
    }

    private static func normalizedIconStem(_ raw: String) -> String {
        var s = raw
        if s.lowercased().hasSuffix(".png") { s = String(s.dropLast(4)) }
        let suffixes = ["~ipad", "~iphone", "~ipod", "@2x", "@3x", "@1x"]
        var changed = true
        while changed {
            changed = false
            let lower = s.lowercased()
            for suffix in suffixes where lower.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
                changed = true
                break
            }
        }
        return s.lowercased()
    }

    private static func isIconFilename(_ filename: String) -> Bool {
        guard let regex = iconFilenamePattern else { return false }
        let range = NSRange(location: 0, length: (filename as NSString).length)
        return regex.firstMatch(in: filename, options: [], range: range) != nil
    }

}
