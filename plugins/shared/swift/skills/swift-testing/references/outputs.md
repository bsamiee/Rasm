# [OUTPUTS]

Output that is itself the product (an image, generated code, a report) is compared with text or a file a person approved, where a value with fields a specification states takes `#expect`. Macro snippets test `URLMacro`, a freestanding `#url("...")` refusing anything other than a string literal.

## [01]-[IMAGES]

macOS has no strategy for a SwiftUI view, and `ImageRenderer` draws one at a stated scale and scheme with no window:

```swift
@MainActor struct BadgeTests {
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
- Shader effects (`.colorEffect`) are missing from a hosted bitmap with no report, so their cases draw through `ImageRenderer` in a Metal test target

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

## [04]-[EXPANSIONS]

`assertMacroExpansion` runs an implementation as a function over source text, so a breakpoint inside it binds and no plug-in process starts:

```swift
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosGenericTestSupport
import SwiftSyntaxMacrosTestSupport
import Testing

@testable import WebMacros

struct URLMacroTests {
    let macros = ["url": MacroSpec(type: URLMacro.self)]

    @Test func expandsALiteral() {
        let call = #"let home = #url("https://a.test")"#
        assertMacroExpansion(call, expandedSource: #"let home = URL(string: "https://a.test")!"#, macroSpecs: macros)
    }

    @Test func refusesAVariable() {
        let refusal = DiagnosticSpec(message: "needs a string literal", line: 1, column: 1)
        assertMacroExpansion("#url(address)", expandedSource: "#url(address)", diagnostics: [refusal], macroSpecs: macros)
    }
}
```

- `SwiftSyntaxMacrosTestSupport` records Swift Testing issues, and a mismatch prints a line diff followed by the whole expansion
- `MemberImportVisibility` takes `SwiftSyntaxMacroExpansion` for `MacroSpec` and `SwiftSyntaxMacrosGenericTestSupport` for `DiagnosticSpec`
- `MacroSpec(type:conformances:)` repeats the list of `@attached(extension, conformances:)`, and `expansion` receives none without it
- Module-qualified uses (`@Module::Macro`) expand only where `MacroSpec(type:moduleName:)` names that module
- Names from `makeUniqueName("value")` expand to `__macro_local_5valuefMu_`, and to `__macro_local_5valuefMu0_` on their second use
- Declarations written around a call reach `context.lexicalContext`, innermost first, so a macro reading its enclosing type is tested inside one
- Macro modules build for the host alone, so a suite for another platform places these tests under `#if canImport(WebMacros)`

## [05]-[DIAGNOSTICS]

Each refusal is a test of message, line, and column, as a diagnostic at the wrong node points its reader at correct code:
- `expandedSource` of a refused freestanding macro is its call, left as written
- Columns count from 1 over UTF-8, and an error thrown from `expansion` stands at the macro's own start
- Failures print an unexpected diagnostic at its place within the macro's own text (`1:1`), where `DiagnosticSpec` takes its place in the whole source
- `DiagnosticSpec(fixIts:)` checks fix-it messages, and `fixedSource:` of the assertion checks the text applying them yields
- Warnings take `severity: .warning`, as the default accepts errors alone

## [06]-[COMPILED_USE]

Expansion tests pass for text that does not compile, so a second target uses each macro and tests what the result does:
- Types with a generic parameter, an access modifier, a nested name, and a member named as a local of the expansion each take one use
- Uses stand under the settings clients build with, as an expansion missing `any` or an import fails only there
- Programs a macro must refuse stay in expansion tests, as a test target holding one does not compile

Uses that compile and answer wrong show what the compiler received, which can differ from expansion text of a test:

```sh
swift build --target <Target> -v -Xswiftc -Xfrontend -Xswiftc -dump-macro-expansions
```

- Expansions print under `@__swiftmacro_<name>` headers for files that build compiles, so an unchanged file is touched first
- Output without `-v` leaves them out
