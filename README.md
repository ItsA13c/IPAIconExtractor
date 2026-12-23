# IPAIconExtractor (`IconExtractor`)

A fast, zero-dependency SwiftUI iOS app that extracts **all full-quality icons** from any `.ipa` file and exports them as lossless PNGs.

## What it extracts
- **Loose icon PNGs** inside `Payload/*.app/` matched against `Info.plist` (`CFBundleIcons`, `CFBundleIconFiles`, `CFBundleIconName`, including alternate icons) and standard iOS icon filename patterns.
- **`Assets.car` (compiled asset catalogs)** — extracted to disk and queried with public `UIImage(named:in:compatibleWith:)` lookups at 1x, 2x, and 3x scales using asset names from `Info.plist` plus icon names found in the catalog, so asset-catalog-only builds work.
- **`iTunesArtwork` / `iTunesArtwork@2x`** from the root of the IPA (PNG or JPEG, converted to PNG).

All images are filtered to square icon dimensions, deduplicated by SHA-256 of their PNG data, sorted largest-first, and saved at native full pixel resolution (never downscaled or JPEG-compressed).

## Where icons are saved
The app enables iOS File Sharing (`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`), so exports land directly in the app's visible Files folder:

```
Files → On My iPhone → IconExtractor/icon-1.png
Files → On My iPhone → IconExtractor/icon-2.png
...
```

- Numbering starts at `icon-1.png` (largest icon) and increments to `icon-n.png`.
- Old `icon-<n>.png` files from previous runs are cleaned up; other files in the folder are untouched.
- Inside the app you can tap **Open in Files**, **Share All**, or tap any individual icon to share its PNG.
- You can also share/open an `.ipa` from Files → **Share** → **IconExtractor**.

## Installing the prebuilt IPA (Releases)
Every tagged release contains `IPAIconExtractor-<tag>.ipa`, built on GitHub's macOS runners for `generic/platform=iOS` (`arm64`, unsigned).

Because it is unsigned, install it by either:
1. Signing it with your Apple ID via **AltStore**, **SideStore**, or **Sideloadly**, or
2. Installing with **TrollStore** on a compatible iOS version.

Requires **iOS 16.0+**.

## Building locally
Open `IPAIconExtractor.xcodeproj` in Xcode 15/16+ and run the `IconExtractor` scheme, or:

```sh
xcodebuild build -project IPAIconExtractor.xcodeproj -scheme IconExtractor \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

## CI
`.github/workflows/build.yml` runs on `macos-latest`:
1. Generates a real compiled `Assets.car` test IPA via `xcrun actool`.
2. Runs unit tests on an available iPhone simulator (ZIP/DEFLATE/ZIP64 reading, binary plists, deduplication, decoy filtering, `iTunesArtwork` PNG/JPEG, `Assets.car` extraction, `icon-n.png` output).
3. Builds Release for `generic/platform=iOS` with code signing disabled.
4. Zips `Payload/IconExtractor.app` into an `.ipa` and uploads it to workflow artifacts and, on `v*` tags (or manual `workflow_dispatch`), to the repository's GitHub Releases.
