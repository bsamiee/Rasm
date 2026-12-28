# [TEXT]

Covers HarfBuzzSharp over SkiaSharp with the Unicode tables of `Meziantou.Framework.Unicode`, from reading order to editing.

## [01]-[PIPELINE]

Text becomes glyphs in stages, each rerun only when its input changes:

| [INDEX] | [STAGE]  | [INPUT]                              | [OWNER]                                | [OUTPUT]                       |
| :-----: | :------- | :----------------------------------- | :------------------------------------- | :----------------------------- |
|  [01]   | Case     | Written text, language               | `UnicodeCaseMapping`                   | Shown text, offset maps        |
|  [02]   | Order    | Shown text, base direction           | `UnicodeBidi.ResolveLevels`            | Level per UTF-16 unit          |
|  [03]   | Itemize  | Levels, scripts, styles, coverage    | `EnumerateScriptRuns`, `SKFontManager` | Runs of one script and face    |
|  [04]   | Shape    | One run, features, axes              | `Font.Shape(Buffer, Feature[])`        | Glyph ids, clusters, positions |
|  [05]   | Break    | Advances, break opportunities, width | `Unicode.EnumerateLineBreaks`          | Lines with run slices          |
|  [06]   | Position | Lines, levels, alignment             | `UnicodeBidi.GetVisualOrder`           | Glyph coordinates              |
|  [07]   | Paint    | Positioned glyphs, paint             | `SKTextBlob`, `SKCanvas`               | Pixels                         |

- Text, style, or direction changes rerun every stage, a new width reruns from breaking on, and paint reshapes nothing
- Items are uniform in script, direction, language, face, and features
- Levels, items, clusters, breaks, and carets hold UTF-16 offsets into the shown text, the unit `string` and native text input use
- Case changes can lengthen text (`ß` to `SS`), so offset maps between written and shown text go grapheme by grapheme
- HarfBuzz caches a shape plan per face, segment properties, features, and axes, and repeated runs with equal properties pay for glyph work alone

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
- Finalizers of HarfBuzzSharp objects leave the native handle open, so each object needs its `Dispose()` call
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
        Shaper(typeface, toSeq(typeface.VariationDesignPosition).Map(static at => new Variation { Tag = (uint)at.Axis, Value = at.Value }).Strict());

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

- Creations that lose the `FindOrAdd` race own a native font, which they dispose as the map keeps the winner
- Each shaping worker holds its own `HarfBuzzSharp.Buffer`, as shaping writes the buffer in place

## [03]-[BUFFER_PROTOCOL]

Buffers hold code points before `Shape` and glyphs after. Protocol around one shape decides edge correctness, and positions return as integers in the `Font.SetScale` scale:
- `AddUtf16(text, itemOffset, itemLength)` adds one item with the whole text as context for joining and mark attachment at run edges
- `AddUtf16` makes clusters offsets into the whole `string`, and `AddUtf32` and `AddCodepoints` make them code point indexes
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
- `GetGlyphInfoSpan()` and `GetGlyphPositionSpan()` read native memory until the next buffer write, and `GlyphInfos` and `GlyphPositions` copy
- `NormalizeGlyphs()` gives canonical in-cluster order for comparing output
- `ReplacementCodepoint` replaces invalid input, and `InvisibleGlyph` sets the glyph for hidden characters
- `SetScale(UnitsPerEm, UnitsPerEm)` returns font units, and pixel values are `value * Size / UnitsPerEm`
- `SetScale(Size * 64, Size * 64)` returns 26.6 fixed point, and `SetScale(Size, Size)` loses subpixel advances
- `XAdvance` accumulates into the pen, `YAdvance` does for vertical scripts, and `XOffset` and `YOffset` displace a glyph alone
- HarfBuzz y grows up and Skia y grows down, and a glyph origin is `(pen + XOffset * s, baseline - YOffset * s)`
- `SKFont.Size`, `ScaleX`, `SkewX`, and `Embolden` change rasterization alone, and `SKFont.Hinting` stays `None` under a scaled canvas

## [04]-[FEATURES_AND_VARIATIONS]

Features select substitutions and positions per run, and variations select a design per font:
- `Feature.Parse` reads HarfBuzz syntax: `"tnum"` enables, `"-liga"` disables, `"aalt=2"` selects an alternate, `"ss01[3:5]"` covers clusters 3 to 4
- `Feature(tag, value, start, end)` ranges are cluster values, in the units of the text added
- Overlapping same-tag features let a later feature win
- Every run gets `ccmp`, `locl`, `mark`, `mkmk`, `rlig`, `abvm`, and `blwm`, and user features override defaults
- Horizontal text adds `calt`, `clig`, `curs`, `dist`, `kern`, `liga`, and `rclt`
- `Font.Shape(buffer, features, shapers)` names shaper engines in order, with `"ot"` as the OpenType shaper
- Kerning and ligatures form inside one item alone, and runs stay as long as their properties allow
- Letter spacing widens clusters after shaping. It turns `liga` and `clig` off, and scripts with joined letters take none
- Raised and lowered text takes `sups` or `subs`, and fonts without them take the size and offset their `OpenTypeMetrics` state
- Variations change advances, and a slider over `wght` reshapes per step
- `SKTypeface` painting the glyphs holds the same variation, or outlines and advances disagree

```csharp
internal static class Axes {
    public static Variation Clamped(Face face, Tag axis, float value) =>
        new() { Tag = axis, Value = face.TryFindVariationAxis(axis, out OpenTypeVarAxisInfo info) ? float.Clamp(value, info.MinValue, info.MaxValue) : value };
}
```

## [05]-[READING_ORDER]

Levels say how text reads, an odd level from right to left. They resolve per paragraph, then reset and order per line:
- `ResolveLevels(paragraph, direction, levels)` takes one paragraph with its separator last and returns the level of the paragraph
- `Auto` follows the first strong letter. Text without one (digits, marks) takes the direction of its culture, `TextInfo.IsRightToLeft`
- Parts that keep a direction of their own (a path, a code span, a quoted name) stand between isolate marks (U+2066 to U+2069) in the text resolved
- Isolate marks added for resolving shift offsets, so their levels drop out before levels meet the text
- `ResetLineLevels(line, paragraphLevel, levels)` gives trailing spaces the level of the paragraph, and runs once lines are known
- Runs shape in the order written, and `GetVisualOrder(levels, visualToLogical)` places those of one line from left to right
- HarfBuzz turns brackets in a right-to-left run and returns its glyphs in visual order

Programs that draw one glyph per character from left to right (a terminal, a DXF reader, a CAD annotation) take text already ordered:
- Break lines first, order each line by itself, and move whole graphemes, so marks stay behind their letter
- Joined letters become presentation forms by `UnicodeProperties.GetJoiningType` of their neighbors, in a font that holds those forms
- Brackets at an odd level take `UnicodeProperties.TryGetBidiMirroringGlyph`, and default ignorables drop out after joining

```csharp
internal static class Visual {
    public static Seq<T> Ordered<T>(Seq<T> runs, Func<T, byte> level) {
        int[] order = new int[runs.Count];
        UnicodeBidi.GetVisualOrder([.. runs.Map(level)], order);
        return toSeq(order).Map(index => runs[index]).Strict();
    }
}
```

## [06]-[BOUNDARIES]

Tables hold their own Unicode version, where `StringInfo` and `char` follow the runtime, so one table answers every boundary of a layout:
- `EnumerateGraphemeClusters` gives the stops of a caret, `EnumerateWordBoundaries` words, spaces, and marks apart from each other
- `EnumerateLineBreaks` gives the offset each next line can start at, and `IsMandatory` marks a line end and the end of the text
- Its strictness and word break parameters match `line-break` and `word-break` of CSS. `KeepAll` holds Korean words together
- Soft hyphens (U+00AD) are break opportunities, and a line broken at one is shaped again with a hyphen in its place
- Thai, Lao, Khmer, and Burmese lines break between words only with a dictionary, which `Meziantou.Framework.Unicode.Dictionaries` holds
- `CreateLineBreakDictionary()` builds its word list on the first call, which text without those scripts can skip
- `EnumerateWordBoundaries` finds no words in those scripts, Chinese, or Japanese
- Neighboring pieces that share an `IcuDictionaryBreakEngine` form one run, which its `FindBreaks` cuts into words
- Enumerators are `ref struct` values, so a method gathers their stops before a query or lambda reads them

```csharp
internal static class Boundaries {
    public static Seq<(int At, bool Ends)> Lines(string text) {
        List<(int At, bool Ends)> stops = [];
        foreach (UnicodeLineBreak stop in Unicode.EnumerateLineBreaks(text, Words(text)))
            stops.Add((stop.Index, stop.IsMandatory));
        return toSeq(stops).Strict();
    }

    private static LineBreakDictionary? Words(string text) =>
        text.Any(static letter => UnicodeProperties.GetLineBreakClass(letter) is UnicodeLineBreakClass.ComplexContext) ? IcuWordDictionary.CreateLineBreakDictionary() : null;
}
```

## [07]-[LINES]

Paragraphs shape once, and one running sum of advances over the shown text measures every line:
- Sums run in the order written, so the last entry of a line less its first is its width, whatever the direction of its runs
- Lines measure to the end of their last letter, as spaces at a break hang past the width
- Breaks at the start of a cluster without `GlyphFlags.UnsafeToBreak` slice the shaped glyphs, and the run at a flagged one shapes again
- Runs shaped again at a break take the line as their text, so letters that joined across the break get their final and initial forms
- New widths come back from shaping again, so a line that no longer fits takes the opportunity before
- Words wider than the line break between graphemes, one grapheme at least
- Text ending in a mandatory break has an empty last line, which takes its height from the primary face
- Tabs end at a stop measured from the start of their line, so their advance is known after breaking
- Ellipses join the kept text as one new text, whose levels resolve again in the direction of the paragraph
- Justified lines widen spaces, and in joined scripts also letters, by kashida glyphs (U+0640)
- `BufferFlags.ProduceSafeToInsertTatweel` marks the clusters a kashida can go before as `GlyphFlags.SafeToInsertTatweel`

```csharp
internal sealed record Measured(Seq<float> Reach, Seq<(int At, int Inked, bool Ends)> Stops) {
    public Seq<(int Start, int End)> Lines(float width) =>
        toSeq(SuperEnumerable.Generate(Line(0, width), line => Line(line.End, width)).TakeUntil(line => line.End == Stops[^1].At)).Strict();

    private (int Start, int End) Line(int start, float width) {
        Seq<(int At, int Inked, bool Ends)> ahead = toSeq(Stops.AsEnumerable().SkipWhile(stop => stop.At <= start).TakeUntil(static stop => stop.Ends)).Strict();
        return (start, ahead.TakeWhile(stop => Reach[stop.Inked] - Reach[start] <= width).Last.IfNone(ahead[0]).At);
    }
}
```

`Reach` holds the sum of advances before each offset, and `Inked` the offset after the last letter ahead of a stop. Empty text has no stops and takes one empty line.

## [08]-[FALLBACK]

Faces resolve per grapheme, so a base, its marks, joiners, and variation selector stay in one face:
- Faces cover a grapheme when `Font.TryGetGlyph` finds each code point other than controls and default ignorables
- `Font.TryGetVariationGlyph(base, selector, out glyph)` tells whether a face holds a variation sequence as its own glyph
- `MatchCharacter` picks Han forms by its language tag, and the tag `und-Zsye` asks for color emoji
- `UnicodeEmoji.HasEmojiPresentation`, U+FE0F, a keycap, and a flag ask for the emoji face even where the text face has a glyph
- U+FE0E keeps the text face
- Neighboring graphemes of one face form one run, as kerning, ligatures, and joins stop at its ends
- Each fallback run shapes with the `Font` of its own face, scaled to the size of the text

## [09]-[CARETS_AND_HITS]

Clusters tie glyphs to text, and carets, hits, and selections read one list of caret places per run:
- Widths of the glyphs of one cluster add up, and the graphemes inside a ligature share its width evenly
- Carets of a right-to-left run count from its right side, so their place is the width of the run less the distance read so far
- Offsets inside a grapheme take the place of its start
- Offsets where directions meet or a line wraps have a place on each side, so a caret holds its side beside its offset
- Hits find the line by height, the run by its place in visual order, and then the nearest caret
- Points before or after a line take the caret at that end
- Selections over mixed directions are one rectangle per visual run, joined where they touch
- Left and right move through carets by place, and word and line moves by offset
- Moves up and down keep the place of the first move until the caret moves otherwise

```csharp
internal static class Carets {
    public static Seq<(int Offset, float X)> Of(Seq<(int Cluster, float Advance)> glyphs, Seq<int> graphemes, int end, bool rightToLeft) {
        Seq<(int Cluster, float Width)> drawn = toSeq(glyphs.AsEnumerable()
            .GroupAdjacent(static glyph => glyph.Cluster, static (cluster, held) => (cluster, held.Sum(static glyph => glyph.Advance)))).Strict();
        Seq<(int Cluster, float Width)> written = rightToLeft ? drawn.Rev() : drawn;
        float width = written.Sum(static held => held.Width);
        return toSeq(from cell in written.AsEnumerable().Zip(written.Scan(0f, static (at, held) => at + held.Width), written.Tail.Map(static next => next.Cluster).Add(end))
                     let stops = graphemes.Filter(stop => stop >= cell.First.Cluster && stop < cell.Third).Strict()
                     from stop in stops.Map((offset, index) => (Offset: offset, Read: cell.Second + cell.First.Width * index / stops.Count))
                     select (stop.Offset, rightToLeft ? width - stop.Read : stop.Read)).Add((end, rightToLeft ? 0f : width)).Strict();
    }

    public static int Hit(Seq<(int Offset, float X)> carets, float x) => carets.AsEnumerable().MinBy(caret => float.Abs(caret.X - x)).Offset;
}
```

`glyphs` holds the output of one `Shape` call as HarfBuzz returns it, and `graphemes` the grapheme stops of the text.

## [10]-[EDITING]

Editors no native field can host hold text, selection, marked range, and history as one value, and each input event returns the next:
- Marked text replaces the range the last composition marked, and the selection that comes with it counts inside the marked text
- Compositions enter the history once, on commit. Cancelling puts back the text and selection from before the first marked text
- Typed letters join one undo step until the caret moves, and a paste or a deletion of a selection starts another
- Line ends become `\n` as text enters, and offsets that come with the text move by what was dropped before them
- Backspace takes a whole grapheme, and in scripts that type marks apart from letters (Arabic, Hebrew, Devanagari) the last code point
- Input methods place their candidate window by the caret rectangle of the marked range, so layout follows each marked text
- Password fields shape one mask glyph per grapheme over the offsets of the hidden text

```csharp
internal sealed record Edited(string Text, int Anchor, int Focus, Option<(int Start, int End)> Marked = default) {
    public Edited Entered(string text, bool marking) {
        (int start, int end) = Marked.IfNone((int.Min(Anchor, Focus), int.Max(Anchor, Focus)));
        int caret = start + text.Length;
        return new(string.Concat(Text.AsSpan(..start), text, Text.AsSpan(end..)), caret, caret, marking && text.Length > 0 ? Some((start, caret)) : None);
    }
}
```
