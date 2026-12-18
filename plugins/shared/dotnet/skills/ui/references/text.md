# [TEXT]

Covers HarfBuzzSharp and RichTextKit over SkiaSharp, from shaping pipeline to editing.

## [01]-[PIPELINE]

Text becomes glyphs in stages, each owned by one type and rerun only when its input changes:

| [INDEX] | [STAGE]  | [INPUT]                               | [OWNER]                                   | [OUTPUT]                            |
| :-----: | :------- | :------------------------------------ | :---------------------------------------- | :---------------------------------- |
|  [01]   | Itemize  | Code points, styles, base direction   | `TextBlock`, `FontMapper`, `FontFallback` | Runs of one script, level, and face |
|  [02]   | Shape    | One run, features, axes               | `Font.Shape(Buffer, Feature[])`           | Glyph ids, clusters, positions      |
|  [03]   | Break    | Shaped runs, `MaxWidth`               | `TextBlock.Layout`                        | Lines with run slices               |
|  [04]   | Position | Lines, `Alignment`, `LineHeight`      | `TextBlock`, `TextLine`, `FontRun`        | Glyph coordinates in block space    |
|  [05]   | Paint    | Positioned glyphs, `TextPaintOptions` | `TextBlock.Paint`, `SKFont`, `SKCanvas`   | Pixels                              |

- Text, style, width, or direction changes rerun every stage, and paint runs per frame and reshapes nothing
- Items are uniform in script, direction, language, face, and features
- HarfBuzz caches a shape plan per face, segment properties, features, and axes, and repeated runs with equal properties pay for glyph work alone
- `FontMapper.TypefaceFromStyle` maps family, weight, width, and slant to an `SKTypeface`, and an override returns app typefaces first
- `TextBlock.FontMapper` sets a mapper per block, and `FontMapper.Default` serves the rest

```csharp
internal sealed class Mapper(SKTypeface brand) : FontMapper {
    public override SKTypeface TypefaceFromStyle(IStyle style, bool ignoreFontVariants) =>
        brand.FamilyName.Equals(style.FontFamily, StringComparison.Ordinal) ? brand : base.TypefaceFromStyle(style, ignoreFontVariants);
}
```

## [02]-[HARFBUZZ_OBJECTS]

Native HarfBuzz objects reference-count, and a scene owns them for its lifetime:

| [INDEX] | [TYPE]   | [CONSTRUCTION]                       | [HOLDS]                                     | [LIFETIME]              |
| :-----: | :------- | :----------------------------------- | :------------------------------------------ | :---------------------- |
|  [01]   | `Blob`   | `ToHarfBuzzBlob()`, `Blob.FromFile`  | Bytes, `Length`, `FaceCount`, `IsImmutable` | Face construction       |
|  [02]   | `Face`   | `new Face(blob, index)`              | Tables, `UnitsPerEm`, `GlyphCount`, axes    | Font construction       |
|  [03]   | `Font`   | `new Font(face)`, `new Font(parent)` | Scale, functions, variation coordinates     | Scene per face and axes |
|  [04]   | `Buffer` | `new Buffer()`                       | Code points, then glyphs, properties        | Thread, cleared per run |

- `SKTypeface.OpenStream(out index).ToHarfBuzzBlob()` wraps memory-backed font bytes without a copy, and its release delegate disposes the stream
- `Face` keeps its own blob reference and `Font` its own face reference, and blob and face handles dispose once the font exists
- `MakeImmutable()` on a `Blob`, `Face`, or `FontFunctions` lets threads share it and makes later setters fail silently
- `Font` and `Buffer` instances serve one thread
- `new Font(parent)` derives a sub-font that inherits the parent's functions and overrides scale or axes alone
- `Font.SetFunctionsOpenType()` reads advances and extents from the tables, and `SetFontFunctions(FontFunctions)` installs a host's metrics callbacks
- `SetScale(x, y)` sets the integer units positions return in, and a new font defaults to `UnitsPerEm`
- `Font.SetVariationCoordsDesign(coords)` takes design values in axis order, and `SetVariationCoordsNormalized` takes 2.14 fixed point as `int`
- `Font.SetVariations(variations)` replaces every setting and resets unlisted axes
- `SetVariationNamedInstance(index)` selects a named instance, cached as a separate static font
- `OpenTypeMetrics.TryGetPosition(tag, out position)` reads x-height, cap height, and underline metrics in scale units
- `Font.TryGetHorizontalFontExtents` gives `Ascender`, a negative `Descender`, and `LineGap`
- Line height is `Ascender - Descender + LineGap` scaled by `Size / UnitsPerEm`
- `Face.HasColorLayers`, `HasColorPng`, and `HasColorSvg` tell which color glyph format a face holds, and a color filter on the paint flattens them

```csharp
internal sealed class Shapers : IDisposable {
    private readonly AtomHashMap<(SKTypeface Typeface, Seq<Variation> Axes), Font> fonts = AtomHashMap<(SKTypeface Typeface, Seq<Variation> Axes), Font>();

    public IO<Font> Shaper(SKTypeface typeface) =>
        Shaper(typeface, toSeq(typeface.VariationDesignPosition).Map(static at => new Variation { Tag = at.Axis, Value = at.Value }).Strict());

    public void Dispose() => fonts.Values.Iter(static held => held.Dispose());

    private IO<Font> Shaper(SKTypeface typeface, Seq<Variation> axes) =>
        fonts.Find((typeface, axes)).Map(static font => IO.pure(font)).IfNone(() =>
            (from opened in use(IO.lift(() => (Blob: typeface.OpenStream(out int index).ToHarfBuzzBlob(), Index: index)), static opened => opened.Blob.Dispose())
             from face in use(() => new Face(opened.Blob, opened.Index))
             from font in IO.lift(() => new Font(face))
             from varied in IO.lift(() => font.SetVariations([.. axes]))
             let kept = fonts.FindOrAdd((typeface, axes), font)
             from released in ReferenceEquals(kept, font) ? IO.pure(unit) : IO.lift(font.Dispose)
             select kept).Bracket());
}
```

- A creation losing the `FindOrAdd` race owns a native font, which it disposes as the map keeps the winner
- Each shaping worker holds its own `HarfBuzzSharp.Buffer`, as shaping writes the buffer in place

## [03]-[BUFFER_PROTOCOL]

Buffers hold code points before `Shape` and glyphs after. Protocol around one shape decides edge correctness, and positions return as integers in the `Font.SetScale` scale:
- `AddUtf32(text, itemOffset, itemLength)` adds one item with the whole text as context for joining and mark attachment at run edges
- `AddUtf32` and `AddCodepoints` make clusters code point indexes, and `AddUtf16` makes them UTF-16 offsets
- Itemizers set `Direction`, `Script`, and `Language` before `Shape`, and `GuessSegmentProperties()` fills unset ones from content and process locale
- `Shape` throws when `Direction` is `Invalid` or `ContentType` is not `Unicode`, and a shaped one reads `Glyphs` until `ClearContents()`
- `ClearContents()` clears direction, script, and language, and `Reset()` restores buffer policy defaults and Unicode functions
- `ClusterLevel.MonotoneGraphemes` merges marks into their base, `MonotoneCharacters` serves a caret per character, `Characters` merges none
- `BufferFlags.BeginningOfText` and `EndOfText` mark a run that opens or closes its paragraph for initial and final forms
- `BufferFlags.RemoveDefaultIgnorables` drops ZWJ and ZWNJ glyphs, and `ProduceUnsafeToConcat` costs and is off by default
- Cluster values map glyphs to text ranges, as normalization, ligatures, and removed default ignorables change the glyph count
- Right-to-left output comes back in visual order with descending clusters, and `ReverseClusters()` turns it back to logical order
- `GlyphInfo.Codepoint` is the glyph id after shaping, and `Cluster` its text index
- `GlyphFlags.UnsafeToBreak` absent means a break at this cluster reshapes to the same glyphs
- Line breakers shape the paragraph once and split at cluster starts, reshaping lines broken at a flagged cluster alone
- `GetGlyphInfoSpan()` and `GetGlyphPositionSpan()` read native memory until the next buffer write, and `GlyphInfos` and `GlyphPositions` copy
- `NormalizeGlyphs()` gives canonical in-cluster order for comparing output
- `ReplacementCodepoint` replaces invalid input, and `InvisibleGlyph` sets the glyph for hidden characters
- `SetScale(UnitsPerEm, UnitsPerEm)` returns font units, and pixel values are `value * Size / UnitsPerEm`
- `SetScale(Size * 64, Size * 64)` returns 26.6 fixed point, and `SetScale(Size, Size)` loses subpixel advances
- `XAdvance` accumulates into the pen, `YAdvance` does for vertical scripts, and `XOffset` and `YOffset` displace a glyph alone
- HarfBuzz y grows up and Skia y grows down, and a glyph origin is `(pen + XOffset * s, baseline - YOffset * s)`
- `SKFont.Size`, `ScaleX`, `SkewX`, and `Embolden` change rasterization alone, and `SKFont.Hinting` stays `None` under a scaled canvas
- Features RichTextKit lacks take a layout engine that shapes with them before wrapping, as advances and clusters feed breaks and carets

## [04]-[FEATURES_AND_VARIATIONS]

Features select substitutions and positions per run, and variations select a design per font:
- `Feature.Parse` reads HarfBuzz syntax: `"tnum"` enables, `"-liga"` disables, `"aalt=2"` selects an alternate, `"ss01[3:5]"` covers clusters 3 to 4
- `Feature(tag, value, start, end)` ranges are cluster values in the indexes passed to `AddUtf32`
- Overlapping same-tag features let a later feature win
- Every run gets `ccmp`, `locl`, `mark`, `mkmk`, `rlig`, `abvm`, and `blwm`, and user features override defaults
- Horizontal text adds `calt`, `clig`, `curs`, `dist`, `kern`, `liga`, and `rclt`
- `Font.Shape(buffer, features, shapers)` names shaper engines in order, with `"ot"` as the OpenType shaper
- Kerning and ligatures form inside one item alone, and runs stay as long as their properties allow
- Variations change advances, and a slider over `wght` reshapes per step
- `SKTypeface` painting the glyphs holds the same variation, or outlines and advances disagree

```csharp
internal static class Axes {
    public static Variation Clamped(Face face, Tag axis, float value) =>
        new() { Tag = axis, Value = face.TryFindVariationAxis(axis, out OpenTypeVarAxisInfo info) ? float.Clamp(value, info.MinValue, info.MaxValue) : value };
}
```

## [05]-[RICHTEXTKIT_BLOCKS]

`StyledText` holds code points with style runs, `TextBlock` lays one paragraph out, and `RichString` builds blocks from a fluent description:
- `InsertText`, `DeleteText`, and `ApplyStyle` edit in code point positions
- Layout property and text writes mark a block stale, and the next measured read, `Paint`, `HitTest`, or `GetCaretInfo` lays it out
- `MaxWidth` at `null` lifts wrapping, and `RenderWidth` sets the alignment width there
- `MaxLines` and `MaxHeight` truncate, `EllipsisEnabled` appends the ellipsis, and `Truncated` reports one
- `MeasuredWidth` and `MeasuredHeight` are the advance box, `MeasuredOverhang` glyph bounds past it, `MeasuredPadding` space inside it
- `Copy(from, length)` and `AddEllipsis()` serve multi-block flows
- `Style` setters throw `InvalidOperationException` once `Seal()` ran, and `Modify(...)` derives a changed copy
- `StyleManager.Default` holds one manager per thread
- `IStyle.ReplacementCharacter` substitutes every code point for a password field
- `FontVariant.SuperScript` and `SubScript` scale and shift the run
- `LineHeight` multiplies the natural height, and `LetterSpacing` adds pixels per cluster
- `TextPaintOptions` defaults to `Antialias` edging, `Normal` hinting, and `SubpixelPositioning`
- `TextPaintOptions.ConfigurePaint(paint, style, isHalo)` runs per drawn run on every paint and assigns handles built once
- `ConfigurePaint` covers underline and strikethrough, and background and selection colors draw outside it
- `FontRun` fields describe completed layout, and replacing glyphs or positions leaves wrapping and caret metrics stale
- RichTextKit shapes each `FontRun` with one shaper per `SKTypeface` kept for the process, at scale 512 through `SetFunctionsOpenType`
- RichTextKit's shaper adds the run's code points alone, guesses script and language, and passes no features
- `TextBlock.ResetPooledMemory()` releases the pooled arrays large blocks grew

```csharp
internal static class Bounds {
    public static SKRect Invalidation(TextBlock block, SKPoint origin) =>
        Grown(block.MeasuredOverhang, SKRect.Create(origin, new SKSize(block.MeasuredWidth, block.MeasuredHeight)));

    private static SKRect Grown(SKRect over, SKRect box) => new(box.Left - over.Left, box.Top - over.Top, box.Right + over.Right, box.Bottom + over.Bottom);
}
```

## [06]-[FALLBACK_CARETS_AND_HITS]

Every code point a face lacks moves its run to another face once per layout, and lines and runs expose the geometry a caret or hit test reads:
- `FontFallback.GetFontRuns(codePoints, typeface, replacementCharacter)` splits at missing glyphs on grapheme boundaries and names a face per piece
- Spaces trigger no fallback
- `FontFallback.CharacterMatcher` is a static `ICharacterMatcher` that passes no language, and CJK unification takes a matcher passing `bcp47`
- Runs shaped through HarfBuzz use one `Face`, and each fallback piece shapes with its own `Font`
- Code point indexes address every RichTextKit member, and `CodePointToCharacterIndex` and `CharacterToCodePointIndex` bridge host `string` offsets
- `FontRun.GetXCoordOfCodePointIndex` gives a caret x inside the run
- `HitTest(x, y)` and `HitTestLine(line, x)` return `OverLine` and `OverCodePointIndex`, -1 outside the glyphs
- `ClosestLine`, `ClosestCodePointIndex`, and `AltCaretPosition` on a hit are always answered
- `CaretPosition(codePointIndex, altPosition)` with `altPosition` sits at a previous line's end on a wrap or across a bidi boundary
- `GetCaretInfo(position)` returns `CaretXCoord`, `LineIndex`, and a `CaretRectangle` sloped for italics
- `CaretIndicies`, `WordBoundaryIndicies`, and `LineIndicies` list legal stops, and `LookupCaretIndex(codePointIndex)` finds a position in the first
- `TextRange.UpdateForEdit(offset, oldLength, newLength)` moves a range across an edit, and `Clamp(maxCodePointIndex)` bounds one

```csharp
internal static class Carets {
    public static SKRect Rect(TextBlock block, CaretPosition caret) => block.GetCaretInfo(caret).CaretRectangle;

    public static CaretPosition Hit(TextBlock block, SKPoint point) => block.HitTest(point.X, point.Y).CaretPosition;

    public static int WordStart(TextBlock block, int codePoint) => toSeq(block.WordBoundaryIndicies).Filter(stop => stop <= codePoint).Last.IfNone(0);

    public static string Selected(TextBlock block, TextRange range, string text) => text[block.CodePointToCharacterIndex(range.Minimum)..block.CodePointToCharacterIndex(range.Maximum)];
}
```

## [07]-[EDITING]

`TextDocument` holds paragraphs, undo, and IME state for an editor no native field can host, and one `ITextDocumentView` per surface receives its changes:
- `ReplaceText(view, range, text, semantics, style)` is one edit
- `EditSemantics.Typing`, `Backspace`, `ForwardDelete`, and `Overtype` coalesce consecutive edits into one undo unit, and `None` seals each
- `Navigate(position, kind, pageSize, ref ghostXCoord)` moves a caret by `NavigationKind` and keeps the column
- `DocumentChangeInfo` holds `CodePointIndex`, `OldLength`, `NewLength`, `Semantics`, `IsUndoing`, and `ImeCaretOffset`
- `UndoManager.OpenGroup(description)` joins edits into one unit, and `Seal()` stops coalescing
- `UndoManager.IsModified` and `MarkUnmodified()` back the saved state
- `StartImeComposition(view, selection)`, `UpdateImeComposition(view, styledText, caretOffset)`, and `FinishImeComposition(view)` bind IME events
- `Paint(canvas, fromYCoord, toYCoord, options)` paints the paragraphs intersecting a vertical window
- `PlainTextMode` with one `DefaultStyle` drops spans while editing, and a styled editor keeps `PlainTextMode` off

```csharp
internal sealed class DocumentView(IStyle style, float width) : ITextDocumentView {
    private readonly TextDocument document = new() { PlainTextMode = true, LineWrap = true, DefaultStyle = style, PageWidth = width };
    private readonly Atom<TextRange> selection = Atom(new TextRange(0));

    public static IO<DocumentView> Registered(IStyle style, float width) =>
        from view in IO.lift(() => new DocumentView(style, width))
        from registered in IO.lift(() => view.document.RegisterView(view))
        select view;

    public void Type(string text) => document.ReplaceText(this, selection.Value, text, EditSemantics.Typing);

    public void Select(SelectionKind kind) => selection.Swap(held => document.GetSelectionRange(held.CaretPosition, kind));

    public void Paint(TextPaintOptions options, SKCanvas canvas, float top, float bottom) => document.Paint(canvas, top, bottom, options);

    void ITextDocumentView.OnReset() => selection.Swap(static _ => new TextRange(0));

    void ITextDocumentView.OnRedraw() => Clamped();

    void ITextDocumentView.OnDocumentWillChange(ITextDocumentView view) => Clamped();

    void ITextDocumentView.OnDocumentDidChange(ITextDocumentView view) => Clamped();

    void ITextDocumentView.OnDocumentChange(ITextDocumentView view, DocumentChangeInfo info) =>
        selection.Swap(held => ReferenceEquals(view, this) || info.IsUndoing
            ? new TextRange(info.CodePointIndex + info.NewLength)
            : held.UpdateForEdit(info.CodePointIndex, info.OldLength, info.NewLength));

    private TextRange Clamped() => selection.Swap(held => held.Clamp(document.Length - 1));
}
```
