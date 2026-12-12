# [SNAPSHOTS]

`SnapshotTesting` compares a value with a file a person approved. Snapshots fit output that is itself the product (an image, generated code, a report), where a value with fields a specification states takes `#expect`.

## [01]-[IMAGES]

macOS has no strategy for a SwiftUI view, and `ImageRenderer` draws one at a stated scale and scheme with no window:

```swift
@MainActor @Suite struct BadgeTests {
    @Test(arguments: [ColorScheme.light, .dark]) func renders(scheme: ColorScheme) throws {
        let renderer = ImageRenderer(content: Text("Ready").padding().background(.background).environment(\.colorScheme, scheme))
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        assertSnapshot(of: image, as: .image(precision: 0.99, perceptualPrecision: 0.98), named: "\(scheme)")
    }
}
```

- Views without a background record transparent pixels, which hide light text of a dark scheme from whoever approves the file
- `perceptualPrecision: 0.98` accepts antialiasing the eye cannot see in each pixel, and `precision` states which share of pixels must pass
- Text, materials, and system colors change with an OS release, so references belong to one OS version and a job on another skips the suite

`ImageRenderer` puts a yellow placeholder in place of `TextField`, `ProgressView`, `List`, and a switch, and leaves `ScrollView` empty. Views holding one draw through `NSHostingView` into a bitmap of stated pixels, with no window:

```swift
@MainActor func drawn(_ view: some View, size: NSSize, in appearance: NSAppearance.Name) throws -> NSImage {
    let host = NSHostingView(rootView: view), image = NSImage(size: size)
    host.appearance = NSAppearance(named: appearance)
    host.frame.size = size
    let pixels = try #require(
        unsafe NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
    pixels.size = size
    host.cacheDisplay(in: host.bounds, to: pixels)
    image.addRepresentation(pixels)
    return image
}
```

- Hosted views take their machine's light or dark setting unless `appearance` states one
- `.image(size:)` over an `NSView` draws at its display's scale, and a reference from another display fails with equal sizes in its message
- `NSView` of zero size traps under `.image`, so its frame is set before
- Hosted `Text` is drawn at one pixel per point and enlarged, so a check of type takes `ImageRenderer`
- `List` draws no row in either form, so its row view takes the snapshot
- Shader effects (`.colorEffect`) are missing from a hosted bitmap with no report, and `ImageRenderer` draws them

## [02]-[TEXT]

Text snapshots diff by line, and an inline one keeps the expected value in the test:

```swift
@Test func reportsTotalsByKey() {
    assertInlineSnapshot(of: ["b": 1, "a": 2], as: .json) {
        """
        {
          "a" : 2,
          "b" : 1
        }
        """
    }
}
```

- `.json` sorts its keys, and `.customDump` of `SnapshotTestingCustomDump` prints any value by field, each stable across runs
- `.lines` fits text code returns, and dates, identifiers, and absolute paths are fixed at their source before it
- Calls without a trailing closure gain one in their source file as the first run ends, so it is read against its input before it is committed
- Values longer than a screen go to a file, as nobody reads them in the test either

## [03]-[RECORDING]

Missing references are written and fail once, and the next run passes against whatever was written:
- `SNAPSHOT_TESTING_RECORD=never` in continuous integration fails a missing reference without writing it, so a retry cannot turn it green
- `.snapshots(record:)` on a suite overrides that variable, so suites leave it out and a developer sets the variable to `failed` or `all` for one run
- Files stand at `__Snapshots__/<File>/<test>.<name>.<extension>`, and an unnamed assertion takes a counter that moves as others join
- Renamed tests leave their old files behind with no report
- `SNAPSHOT_ARTIFACTS` names a folder for images that failed, and Swift Testing attaches them to the result bundle
- Packages declare `__Snapshots__` under a target's `exclude`, as SwiftPM otherwise warns of unhandled files
