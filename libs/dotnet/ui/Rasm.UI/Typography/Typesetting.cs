using System.Collections.Generic;
using System.Globalization;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using HarfBuzzSharp;
using ICU4N;
using ICU4N.Globalization;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal enum RunKind {
    Normal,
    TrailingWhitespace,
    Ellipsis,
}

internal readonly record struct TextRasterOptions(SKFontEdging Edging, SKFontHinting Hinting, bool SubpixelPositioning);

internal sealed record TextStyle {
    internal required string FontFamily { get; init; }
    internal Seq<string> FallbackFamilies { get; init; }
    internal float FontSize { get; init; }
    internal int FontWeight { get; init; }
    internal SKFontStyleWidth FontWidth { get; init; }
    internal bool FontItalic { get; init; }
    internal float LineHeight { get; init; }
    internal float LetterSpacing { get; init; }
    internal TextDirection TextDirection { get; init; }
    internal char ReplacementCharacter { get; init; }
    internal Seq<Feature> Features { get; init; }
    internal Option<FontVariant> Variant { get; init; }
    internal HashMap<Tag, float> Variations { get; init; }
    internal Seq<SKFontPaletteOverride> Palette { get; init; }
    internal bool Dark { get; init; }
    internal Option<SKTypeface> Fallback { get; init; }
    internal Option<CultureInfo> Language { get; init; }
    internal Option<Script> Script { get; init; }
    internal Option<float> Cell { get; init; }
    internal Option<int> Ordinal { get; init; }
    internal Option<int> Part { get; init; }
}

internal sealed record GlyphInk(SKColorF Color, UnderlineStyle Underline, StrikeThroughStyle StrikeThrough,
    Option<SKColorF> Ground, Option<(SKColorF Color, float Width, float Blur)> Halo) {
    internal bool InheritsColor { get; init; }
    internal Option<SKColorF> UnderlineColor { get; init; }
}

internal sealed record Inking(GlyphInk Plain, Seq<GlyphInk> Spans, Option<float> Stroked, Option<((int Start, int End) Range, SKColorF Color)> Selection) {
    internal GlyphInk Of(Typeset.Run run) => run.Style.Ordinal.Bind(index => Spans.At(index)).IfNone(Plain);
}

// --- [BIDI] ----------------------------------------------------------------------------

internal static class Bidi {
    private const int MaxDepth = 125;
    private const int MaxBracketDepth = 63;
    private const int FirstRightToLeft = 0x0590;

    internal sealed record Result(TextDirection BaseDirection, byte BaseLevel, byte[] Levels, UCharacterDirection[] OriginalTypes) {
        internal byte[] LineLevels(int start, int end) {
            int length = end - start;
            if (length <= 0) return [];
            byte[] line = new byte[length];
            System.Array.Copy(Levels, start, line, 0, length);
            bool reset = true;
            for (int index = length - 1; index >= 0; index--) {
                UCharacterDirection original = OriginalTypes[start + index];
                if (original is UCharacterDirection.BlockSeparator or UCharacterDirection.SegmentSeparator) {
                    line[index] = BaseLevel;
                    reset = true;
                } else if (original is UCharacterDirection.WhiteSpaceNeutral or UCharacterDirection.FirstStrongIsolate
                    or UCharacterDirection.LeftToRightIsolate or UCharacterDirection.RightToLeftIsolate
                    or UCharacterDirection.PopDirectionalIsolate || IsRemoved(original)) {
                    if (reset) line[index] = BaseLevel;
                } else {
                    reset = false;
                }
            }
            return line;
        }
    }

    internal static Result Resolve(string text, TextDirection requested, CultureInfo culture) {
        int length = text.Length;
        if (length is 0) {
            byte emptyLevel = requested switch {
                TextDirection.RTL => 1,
                TextDirection.LTR => 0,
                _ => culture.TextInfo.IsRightToLeft ? (byte)1 : (byte)0,
            };
            return new(emptyLevel is 1 ? TextDirection.RTL : TextDirection.LTR, emptyLevel, [], []);
        }
        if (requested is not TextDirection.RTL && (requested is TextDirection.LTR || !culture.TextInfo.IsRightToLeft) && IsPureLeftToRight(text)) {
            byte[] zeroLevels = new byte[length];
            UCharacterDirection[] types = new UCharacterDirection[length];
            for (int index = 0; index < length; index++) types[index] = UChar.GetDirection(text[index]);
            return new(TextDirection.LTR, 0, zeroLevels, types);
        }
        return ResolveFull(text, requested, culture);
    }

    internal static Seq<T> VisualOrder<T>(Seq<T> logical, Func<T, byte> levelOf) {
        if (logical.Count <= 1) return logical;
        T[] items = [.. logical];
        byte[] levels = System.Array.ConvertAll(items, item => levelOf(item));
        byte maxLevel = 0;
        byte minOdd = byte.MaxValue;
        foreach (byte level in levels) {
            if (level > maxLevel) maxLevel = level;
            if ((level & 1) is 1 && level < minOdd) minOdd = level;
        }
        if (minOdd == byte.MaxValue) return logical;
        for (int current = maxLevel; current >= minOdd; current--) {
            int index = 0;
            while (index < items.Length) {
                while (index < items.Length && levels[index] < current) index++;
                int start = index;
                while (index < items.Length && levels[index] >= current) index++;
                if (index - start > 1) {
                    System.Array.Reverse(items, start, index - start);
                    System.Array.Reverse(levels, start, index - start);
                }
            }
        }
        return toSeq(items).Strict();
    }

    private static bool IsPureLeftToRight(string text) {
        ReadOnlySpan<char> span = text.AsSpan();
        if (!span.ContainsAnyExceptInRange('\0', (char)(FirstRightToLeft - 1))) return true;
        foreach (Rune rune in text.EnumerateRunes()) {
            if (rune.Value >= FirstRightToLeft && UChar.GetDirection(rune.Value) is UCharacterDirection.RightToLeft or UCharacterDirection.RightToLeftArabic
                or UCharacterDirection.ArabicNumber or UCharacterDirection.LeftToRightEmbedding or UCharacterDirection.LeftToRightOverride
                or UCharacterDirection.RightToLeftEmbedding or UCharacterDirection.RightToLeftOverride or UCharacterDirection.PopDirectionalFormat
                or UCharacterDirection.FirstStrongIsolate or UCharacterDirection.LeftToRightIsolate
                or UCharacterDirection.RightToLeftIsolate or UCharacterDirection.PopDirectionalIsolate)
                return false;
        }
        return true;
    }

    private static Result ResolveFull(string text, TextDirection requested, CultureInfo culture) {
        List<(int Start, int Length, int CodePoint, UCharacterDirection Original)> points = new(text.Length);
        for (int offset = 0; offset < text.Length;) {
            int cp = char.IsHighSurrogate(text[offset]) && offset + 1 < text.Length && char.IsLowSurrogate(text[offset + 1])
                ? char.ConvertToUtf32(text[offset], text[offset + 1])
                : text[offset];
            int step = cp > 0xFFFF ? 2 : 1;
            points.Add((offset, step, cp, UChar.GetDirection(cp)));
            offset += step;
        }
        int count = points.Count;
        UCharacterDirection[] original = new UCharacterDirection[count];
        UCharacterDirection[] types = new UCharacterDirection[count];
        int[] codePoints = new int[count];
        for (int i = 0; i < count; i++) {
            codePoints[i] = points[i].CodePoint;
            original[i] = points[i].Original;
            types[i] = points[i].Original;
        }
        byte baseLevel = requested switch {
            TextDirection.LTR => 0,
            TextDirection.RTL => 1,
            _ => FirstStrongLevel(original, 0, count, culture.TextInfo.IsRightToLeft ? (byte)1 : (byte)0),
        };
        byte[] levels = ExplicitLevels(original, types, baseLevel);
        ResolveSequences(codePoints, original, types, levels, baseLevel);
        byte[] utf16Levels = new byte[text.Length];
        UCharacterDirection[] utf16Orig = new UCharacterDirection[text.Length];
        for (int i = 0; i < count; i++) {
            (int start, int step, _, UCharacterDirection dir) = points[i];
            utf16Levels[start] = levels[i];
            utf16Orig[start] = dir;
            if (step is 2) {
                utf16Levels[start + 1] = levels[i];
                utf16Orig[start + 1] = dir;
            }
        }
        return new(baseLevel is 1 ? TextDirection.RTL : TextDirection.LTR, baseLevel, utf16Levels, utf16Orig);
    }

    private static byte FirstStrongLevel(UCharacterDirection[] dirs, int start, int end, byte fallback) {
        int isolateDepth = 0;
        for (int i = start; i < end; i++) {
            switch (dirs[i]) {
                case UCharacterDirection.LeftToRightIsolate:
                case UCharacterDirection.RightToLeftIsolate:
                case UCharacterDirection.FirstStrongIsolate:
                    isolateDepth++;
                    break;
                case UCharacterDirection.PopDirectionalIsolate:
                    if (isolateDepth > 0) isolateDepth--;
                    break;
                case UCharacterDirection.LeftToRight when isolateDepth is 0:
                    return 0;
                case UCharacterDirection.RightToLeft when isolateDepth is 0:
                case UCharacterDirection.RightToLeftArabic when isolateDepth is 0:
                    return 1;
            }
        }
        return fallback;
    }

    private static byte[] ExplicitLevels(UCharacterDirection[] original, UCharacterDirection[] types, byte baseLevel) {
        int count = original.Length;
        byte[] levels = new byte[count];
        (byte Level, byte Override, bool Isolate)[] stack = new (byte, byte, bool)[MaxDepth + 2];
        int top = 0;
        stack[0] = (baseLevel, 0, false);
        int overflowIsolates = 0;
        int overflowEmbeddings = 0;
        int validIsolates = 0;

        for (int i = 0; i < count; i++) {
            UCharacterDirection dir = original[i];
            if (dir is UCharacterDirection.BlockSeparator) {
                levels[i] = baseLevel;
                types[i] = UCharacterDirection.BlockSeparator;
                top = 0;
                overflowIsolates = 0;
                overflowEmbeddings = 0;
                validIsolates = 0;
                continue;
            }
            if (dir is UCharacterDirection.RightToLeftEmbedding or UCharacterDirection.LeftToRightEmbedding
                or UCharacterDirection.RightToLeftOverride or UCharacterDirection.LeftToRightOverride) {
                bool isRtl = dir is UCharacterDirection.RightToLeftEmbedding or UCharacterDirection.RightToLeftOverride;
                byte next = isRtl ? NextOdd(stack[top].Level) : NextEven(stack[top].Level);
                byte ovr = dir is UCharacterDirection.LeftToRightOverride ? (byte)1 : dir is UCharacterDirection.RightToLeftOverride ? (byte)2 : (byte)0;
                if (next <= MaxDepth && overflowIsolates is 0 && overflowEmbeddings is 0) {
                    stack[++top] = (next, ovr, false);
                } else if (overflowIsolates is 0) {
                    overflowEmbeddings++;
                }
                levels[i] = stack[top].Level;
                continue;
            }
            if (dir is UCharacterDirection.RightToLeftIsolate or UCharacterDirection.LeftToRightIsolate or UCharacterDirection.FirstStrongIsolate) {
                levels[i] = stack[top].Level;
                ApplyOverride(types, i, stack[top].Override);
                bool isRtl = dir is UCharacterDirection.RightToLeftIsolate
                    || (dir is UCharacterDirection.FirstStrongIsolate && ResolveFsi(original, i) is 1);
                byte next = isRtl ? NextOdd(stack[top].Level) : NextEven(stack[top].Level);
                if (next <= MaxDepth && overflowIsolates is 0 && overflowEmbeddings is 0) {
                    validIsolates++;
                    stack[++top] = (next, 0, true);
                } else {
                    overflowIsolates++;
                }
                continue;
            }
            if (dir is UCharacterDirection.PopDirectionalIsolate) {
                if (overflowIsolates > 0) {
                    overflowIsolates--;
                } else if (validIsolates > 0) {
                    overflowEmbeddings = 0;
                    while (top > 0 && !stack[top].Isolate) top--;
                    if (top > 0) top--;
                    validIsolates--;
                }
                levels[i] = stack[top].Level;
                ApplyOverride(types, i, stack[top].Override);
                continue;
            }
            if (dir is UCharacterDirection.PopDirectionalFormat) {
                if (overflowIsolates is 0) {
                    if (overflowEmbeddings > 0) overflowEmbeddings--;
                    else if (!stack[top].Isolate && top > 0) top--;
                }
                levels[i] = stack[top].Level;
                continue;
            }
            levels[i] = stack[top].Level;
            if (dir is not UCharacterDirection.BoundaryNeutral) ApplyOverride(types, i, stack[top].Override);
        }
        return levels;
    }

    private static byte ResolveFsi(UCharacterDirection[] original, int fsiIndex) {
        int depth = 1;
        int end = original.Length;
        for (int j = fsiIndex + 1; j < original.Length; j++) {
            if (original[j] is UCharacterDirection.LeftToRightIsolate or UCharacterDirection.RightToLeftIsolate or UCharacterDirection.FirstStrongIsolate) depth++;
            else if (original[j] is UCharacterDirection.PopDirectionalIsolate && --depth is 0) {
                end = j;
                break;
            }
        }
        return FirstStrongLevel(original, fsiIndex + 1, end, 0);
    }

    private static void ResolveSequences(int[] codePoints, UCharacterDirection[] original, UCharacterDirection[] types, byte[] levels, byte baseLevel) {
        int count = types.Length;
        List<int> kept = new(count);
        for (int i = 0; i < count; i++) {
            if (!IsRemoved(original[i])) kept.Add(i);
        }
        if (kept.Count is 0) return;

        List<(int Start, int End, byte Level)> runs = [];
        int rStart = 0;
        while (rStart < kept.Count) {
            byte lvl = levels[kept[rStart]];
            int rEnd = rStart + 1;
            while (rEnd < kept.Count && levels[kept[rEnd]] == lvl
                && !IsIsolateInitiator(original[kept[rEnd - 1]])
                && original[kept[rEnd]] is not UCharacterDirection.PopDirectionalIsolate)
                rEnd++;
            runs.Add((rStart, rEnd, lvl));
            rStart = rEnd;
        }

        int[] nextRun = new int[runs.Count];
        bool[] hasPrev = new bool[runs.Count];
        System.Array.Fill(nextRun, -1);
        for (int r = 0; r < runs.Count; r++) {
            if (!IsIsolateInitiator(original[kept[runs[r].End - 1]])) continue;
            int depth = 1;
            for (int k = r + 1; k < runs.Count; k++) {
                if (runs[k].Level == runs[r].Level && original[kept[runs[k].Start]] is UCharacterDirection.PopDirectionalIsolate) {
                    if (--depth is 0) {
                        nextRun[r] = k;
                        hasPrev[k] = true;
                        break;
                    }
                }
                if (runs[k].Level == runs[r].Level && IsIsolateInitiator(original[kept[runs[k].End - 1]])) depth++;
            }
        }

        for (int r = 0; r < runs.Count; r++) {
            if (hasPrev[r]) continue;
            List<int> seq = [];
            int last = r;
            for (int cur = r; cur >= 0; cur = nextRun[cur]) {
                last = cur;
                for (int j = runs[cur].Start; j < runs[cur].End; j++) seq.Add(kept[j]);
            }
            byte seqLevel = runs[r].Level;
            byte prevLevel = runs[r].Start > 0 ? levels[kept[runs[r].Start - 1]] : baseLevel;
            bool endsUnmatchedIsolate = IsIsolateInitiator(original[kept[runs[last].End - 1]]) && nextRun[last] < 0;
            byte nextLevel = !endsUnmatchedIsolate && runs[last].End < kept.Count ? levels[kept[runs[last].End]] : baseLevel;
            UCharacterDirection sos = (byte.Max(prevLevel, seqLevel) & 1) is 1 ? UCharacterDirection.RightToLeft : UCharacterDirection.LeftToRight;
            UCharacterDirection eos = (byte.Max(nextLevel, seqLevel) & 1) is 1 ? UCharacterDirection.RightToLeft : UCharacterDirection.LeftToRight;
            ResolveSequence(seq, codePoints, original, types, levels, seqLevel, sos, eos);
        }
    }

    private static void ResolveSequence(List<int> seq, int[] codePoints, UCharacterDirection[] original, UCharacterDirection[] types, byte[] levels,
        byte seqLevel, UCharacterDirection sos, UCharacterDirection eos) {
        int n = seq.Count;
        UCharacterDirection embed = (seqLevel & 1) is 1 ? UCharacterDirection.RightToLeft : UCharacterDirection.LeftToRight;

        UCharacterDirection prev = sos;
        for (int i = 0; i < n; i++) {
            int idx = seq[i];
            if (types[idx] is UCharacterDirection.DirNonSpacingMark) {
                types[idx] = IsIsolateInitiator(prev) || prev is UCharacterDirection.PopDirectionalIsolate ? UCharacterDirection.OtherNeutral : prev;
            }
            prev = types[idx];
        }

        UCharacterDirection strong = sos;
        for (int i = 0; i < n; i++) {
            int idx = seq[i];
            if (types[idx] is UCharacterDirection.LeftToRight or UCharacterDirection.RightToLeft or UCharacterDirection.RightToLeftArabic) strong = types[idx];
            else if (types[idx] is UCharacterDirection.EuropeanNumber && strong is UCharacterDirection.RightToLeftArabic) types[idx] = UCharacterDirection.ArabicNumber;
        }

        for (int i = 0; i < n; i++) {
            if (types[seq[i]] is UCharacterDirection.RightToLeftArabic) types[seq[i]] = UCharacterDirection.RightToLeft;
        }

        for (int i = 1; i < n - 1; i++) {
            UCharacterDirection cur = types[seq[i]];
            UCharacterDirection before = types[seq[i - 1]];
            UCharacterDirection after = types[seq[i + 1]];
            if (cur is UCharacterDirection.EuropeanNumberSeparator && before is UCharacterDirection.EuropeanNumber && after is UCharacterDirection.EuropeanNumber)
                types[seq[i]] = UCharacterDirection.EuropeanNumber;
            else if (cur is UCharacterDirection.CommonNumberSeparator && before == after && before is UCharacterDirection.EuropeanNumber or UCharacterDirection.ArabicNumber)
                types[seq[i]] = before;
        }

        for (int i = 0; i < n; i++) {
            if (types[seq[i]] is not UCharacterDirection.EuropeanNumberTerminator) continue;
            int runStart = i;
            while (i + 1 < n && types[seq[i + 1]] is UCharacterDirection.EuropeanNumberTerminator) i++;
            bool touchesEn = (runStart > 0 && types[seq[runStart - 1]] is UCharacterDirection.EuropeanNumber)
                || (i + 1 < n && types[seq[i + 1]] is UCharacterDirection.EuropeanNumber);
            if (touchesEn) {
                for (int j = runStart; j <= i; j++) types[seq[j]] = UCharacterDirection.EuropeanNumber;
            }
        }

        for (int i = 0; i < n; i++) {
            if (types[seq[i]] is UCharacterDirection.EuropeanNumberSeparator or UCharacterDirection.EuropeanNumberTerminator or UCharacterDirection.CommonNumberSeparator)
                types[seq[i]] = UCharacterDirection.OtherNeutral;
        }

        strong = sos;
        for (int i = 0; i < n; i++) {
            int idx = seq[i];
            if (types[idx] is UCharacterDirection.LeftToRight or UCharacterDirection.RightToLeft) strong = types[idx];
            else if (types[idx] is UCharacterDirection.EuropeanNumber && strong is UCharacterDirection.LeftToRight) types[idx] = UCharacterDirection.LeftToRight;
        }

        ResolveBrackets(seq, codePoints, original, types, embed, sos);

        for (int i = 0; i < n; i++) {
            if (!IsNeutralOrIsolate(types[seq[i]])) continue;
            int runStart = i;
            while (i + 1 < n && IsNeutralOrIsolate(types[seq[i + 1]])) i++;
            UCharacterDirection lead = runStart > 0 ? StrongForNeutral(types[seq[runStart - 1]]) : sos;
            UCharacterDirection trail = i + 1 < n ? StrongForNeutral(types[seq[i + 1]]) : eos;
            UCharacterDirection resolved = lead == trail ? lead : embed;
            for (int j = runStart; j <= i; j++) types[seq[j]] = resolved;
        }

        bool odd = (seqLevel & 1) is 1;
        for (int i = 0; i < n; i++) {
            int idx = seq[i];
            levels[idx] = (odd, types[idx]) switch {
                (false, UCharacterDirection.RightToLeft) => (byte)(seqLevel + 1),
                (false, UCharacterDirection.ArabicNumber or UCharacterDirection.EuropeanNumber) => (byte)(seqLevel + 2),
                (true, UCharacterDirection.LeftToRight or UCharacterDirection.EuropeanNumber or UCharacterDirection.ArabicNumber) => (byte)(seqLevel + 1),
                _ => seqLevel,
            };
        }
    }

    private static void ResolveBrackets(List<int> seq, int[] codePoints, UCharacterDirection[] original, UCharacterDirection[] types,
        UCharacterDirection embed, UCharacterDirection sos) {
        (int SeqPos, int Closing)[] opens = new (int, int)[MaxBracketDepth];
        int openTop = 0;
        List<(int Open, int Close)> pairs = [];
        for (int i = 0; i < seq.Count; i++) {
            int idx = seq[i];
            if (types[idx] is not UCharacterDirection.OtherNeutral) continue;
            int cp = codePoints[idx];
            int bpt = UChar.GetIntPropertyValue(cp, UProperty.Bidi_Paired_Bracket_Type);
            if (bpt is BidiPairedBracketType.Open) {
                if (openTop >= MaxBracketDepth) break;
                opens[openTop++] = (i, CanonicalBracket(UChar.GetBidiPairedBracket(cp)));
            } else if (bpt is BidiPairedBracketType.Close) {
                int canonical = CanonicalBracket(cp);
                for (int s = openTop - 1; s >= 0; s--) {
                    if (opens[s].Closing == canonical) {
                        pairs.Add((opens[s].SeqPos, i));
                        openTop = s;
                        break;
                    }
                }
            }
        }
        pairs.Sort(static (a, b) => a.Open.CompareTo(b.Open));
        UCharacterDirection opposite = embed is UCharacterDirection.LeftToRight ? UCharacterDirection.RightToLeft : UCharacterDirection.LeftToRight;
        foreach ((int openPos, int closePos) in pairs) {
            bool foundEmbed = false;
            bool foundOpposite = false;
            for (int k = openPos + 1; k < closePos; k++) {
                UCharacterDirection inner = StrongForNeutral(types[seq[k]]);
                if (inner == embed) {
                    foundEmbed = true;
                    break;
                }
                if (inner == opposite) foundOpposite = true;
            }
            if (!foundEmbed && !foundOpposite) continue;
            UCharacterDirection chosen = embed;
            if (!foundEmbed) {
                UCharacterDirection context = sos;
                for (int k = openPos - 1; k >= 0; k--) {
                    UCharacterDirection before = StrongForNeutral(types[seq[k]]);
                    if (before is UCharacterDirection.LeftToRight or UCharacterDirection.RightToLeft) {
                        context = before;
                        break;
                    }
                }
                chosen = context == opposite ? opposite : embed;
            }
            types[seq[openPos]] = chosen;
            types[seq[closePos]] = chosen;
            for (int k = openPos + 1; k < seq.Count && original[seq[k]] is UCharacterDirection.DirNonSpacingMark; k++) types[seq[k]] = chosen;
            for (int k = closePos + 1; k < seq.Count && original[seq[k]] is UCharacterDirection.DirNonSpacingMark; k++) types[seq[k]] = chosen;
        }
    }

    private static int CanonicalBracket(int cp) => cp switch { 0x2329 => 0x3008, 0x232A => 0x3009, _ => cp };

    private static byte NextEven(byte level) => (byte)((level + 2) & ~1);

    private static byte NextOdd(byte level) => (byte)((level + 1) | 1);

    private static void ApplyOverride(UCharacterDirection[] types, int index, byte ovr) {
        if (ovr is 1) types[index] = UCharacterDirection.LeftToRight;
        else if (ovr is 2) types[index] = UCharacterDirection.RightToLeft;
    }

    private static bool IsRemoved(UCharacterDirection dir)
        => dir is UCharacterDirection.LeftToRightEmbedding or UCharacterDirection.RightToLeftEmbedding
            or UCharacterDirection.LeftToRightOverride or UCharacterDirection.RightToLeftOverride
            or UCharacterDirection.PopDirectionalFormat or UCharacterDirection.BoundaryNeutral;

    private static bool IsIsolateInitiator(UCharacterDirection dir)
        => dir is UCharacterDirection.LeftToRightIsolate or UCharacterDirection.RightToLeftIsolate or UCharacterDirection.FirstStrongIsolate;

    private static bool IsNeutralOrIsolate(UCharacterDirection dir)
        => dir is UCharacterDirection.BlockSeparator or UCharacterDirection.SegmentSeparator
            or UCharacterDirection.WhiteSpaceNeutral or UCharacterDirection.OtherNeutral
            or UCharacterDirection.FirstStrongIsolate or UCharacterDirection.LeftToRightIsolate
            or UCharacterDirection.RightToLeftIsolate or UCharacterDirection.PopDirectionalIsolate;

    private static UCharacterDirection StrongForNeutral(UCharacterDirection dir)
        => dir is UCharacterDirection.EuropeanNumber or UCharacterDirection.ArabicNumber ? UCharacterDirection.RightToLeft : dir;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {

    // --- [RESOLUTION]

    private const float DefaultFontSize = 16f;
    private const int DefaultFontWeight = 400;
    private const float DefaultLineHeight = 1f;

    internal static TextStyle Face(Shaping shaping, TextFace face, float size, float tracking) {
        float points = face.Size.IfNone(size > 0f ? size : DefaultFontSize);
        TextStyle resolved = new() {
            FontFamily = face.Family.IfNone(static () => SKTypeface.Default.FamilyName),
            FallbackFamilies = face.FallbackFamilies,
            FontSize = points,
            FontWeight = face.Weight.Map(static weight => (int)weight).IfNone(DefaultFontWeight),
            FontWidth = face.Width.IfNone(SKFontStyleWidth.Normal),
            FontItalic = face.Italic.IfNone(false),
            LineHeight = face.LineHeight.IfNone(DefaultLineHeight),
            LetterSpacing = face.LetterSpacing.IfNone(0f) + tracking * points,
            TextDirection = face.Direction.IfNone(TextDirection.Auto),
            ReplacementCharacter = face.Replacement.IfNone('\0'),
            Features = toSeq(face.Features.AsIterable().Select(static feature => new Feature(feature.Key, feature.Value))),
            Variant = face.Variant.Filter(static variant => Varied(variant).IsSome),
            Variations = face.Variations,
        };
        return resolved with {
            Cell = (from primary in Some(shaping.Instance(shaping.Typeface(resolved), resolved))
                .Filter(static primary => primary.IsFixedPitch)
                    let font = shaping.HarfBuzzFont(primary)
                    from zero in font.TryGetGlyph('0', out uint glyph) ? Some(glyph) : None
                    select font.GetHorizontalGlyphAdvance(zero) * PerUnit(primary, resolved.FontSize)).Filter(static width => width > 0f),
        };
    }

    internal static (Passage Passage, Inking Inking) Composed(Shaping shaping, Cascade cascade, View.Text text, Option<TextSelection> selection, CultureInfo culture) {
        RoleStyle style = cascade.Enclosing;
        (TextStyle Face, GlyphInk Ink, TextCase Case) inherited = Resolved(shaping, style);
        (TextStyle Face, GlyphInk Ink, TextCase Case) plain = (inherited.Face, inherited.Ink with { InheritsColor = true }, inherited.Case);
        Seq<ImeClause> clauses = selection.Match(
            Some: static held => held.Clauses.IsEmpty
                ? held.Marked.Map(static range => Seq(new ImeClause(range.Start, range.End, ImeClauseRole.Input))).IfNone([])
                : held.Clauses,
            None: static () => []);
        var states = style.Phase.Marks.TryAdd(style.Phase.Tone);
        SKColorF inputColor = Colored(cascade.Resolve(StyleRole.Quiet, states));
        SKColorF convertedColor = inherited.Ink.Color;
        SKColorF targetColor = Colored(cascade.Resolve(StyleRole.Link, states));
        Seq<(string Text, TextStyle Style, GlyphInk Ink)> spans = text.Placeholder.Filter(_ => text.Spans.ForAll(static span => span.Text.Length is 0)).Match(
            Some: placeholder => Seq((Cased(placeholder, plain.Case, culture), plain.Face with { Ordinal = 0, ReplacementCharacter = '\0' },
                inherited.Ink with { Color = Colored(cascade.Resolve(StyleRole.Placeholder, states)) })),
            None: () => Headed(text.Spans, clauses)
                .Map((held, index) => Spanned(held, index, culture, held.Span is { Role.IsNone: true, States.IsEmpty: true }
                    ? plain
                    : Resolved(shaping, cascade.Resolve(held.Span.Role.IfNone(style.Role), held.Span.States.Union(states))),
                    inputColor, convertedColor, targetColor))).Strict();
        return (new Passage(shaping, culture, plain.Face, spans.Map(static span => (span.Text, span.Style))
            .Strict(), text.Alignment, text.MaxLines, text.MaxHeight, text.Truncation),
            new Inking(plain.Ink, spans.Map(static span => span.Ink).Strict(), style.Face.Stroked | style.Type.Face.Stroked,
                from held in selection
                let chosen = cascade.Resolve(StyleRole.Selection, [])
                from fill in chosen.Solid
                from color in chosen.Color(fill)
                select (held.Range, color)));
    }

    private static Seq<(Span Span, int Head, Option<ImeClauseRole> Clause)> Headed(Seq<Span> spans, Seq<ImeClause> clauses) {
        Seq<(Span Span, int Head)> grouped = spans.Fold(Seq<(Span Span, int Head)>(), static (held, span) =>
            held.Add((span, held.Last.Filter(prior => span.Part.IsSome && prior.Span.Part == span.Part).Map(static prior => prior.Head).IfNone(held.Count))));
        return clauses.IsEmpty
            ? grouped.Filter(static held => held.Span.Text.Length > 0).Map(static held => (held.Span, held.Head, Option<ImeClauseRole>.None)).Strict()
            : grouped.Offsets(0, static (start, held) => start + held.Span.Text.Length,
                (held, start) => Span.Cut([held.Span], clauses.Bind(clause => Seq(clause.Start - start, clause.End - start)))
                    .Offsets(start, static (at, piece) => at + piece.Text.Length, (piece, at) => (
                        Span: piece,
                        held.Head,
                        Clause: clauses.Find(clause => at >= clause.Start && at < clause.End).Map(static clause => clause.Role)))).Flatten().Strict();
    }

    private static (string Text, TextStyle Style, GlyphInk Ink) Spanned((Span Span, int Head, Option<ImeClauseRole> Clause) held,
        int index, CultureInfo culture, (TextStyle Face, GlyphInk Ink, TextCase Case) resolved, SKColorF inputColor, SKColorF convertedColor, SKColorF targetColor)
        => (Cased(held.Span.Text, resolved.Case, held.Span.Language.IfNone(culture)),
            resolved.Face with { Language = held.Span.Language, Ordinal = index, Part = held.Span.Part.Map(_ => held.Head) },
            held.Clause.Match(
                Some: role => role switch {
                    ImeClauseRole.Input => resolved.Ink with { Underline = UnderlineStyle.ImeInput, UnderlineColor = Some(inputColor) },
                    ImeClauseRole.Converted => resolved.Ink with { Underline = UnderlineStyle.ImeConverted, UnderlineColor = Some(convertedColor) },
                    ImeClauseRole.TargetConverted => resolved.Ink with { Underline = UnderlineStyle.ImeTargetConverted, UnderlineColor = Some(targetColor) },
                },
                None: () => resolved.Ink));

    private static (TextStyle Face, GlyphInk Ink, TextCase Case) Resolved(Shaping shaping, RoleStyle style) {
        TextFace face = style.Type.Face.Combine(style.Face);
        TextStyle resolved = Face(shaping, face, style.Type.Size, style.Type.Tracking) with {
            Palette = toSeq(face.Palette.AsIterable()).Choose(entry => style.Color(entry.Value)
                .Map(color => new SKFontPaletteOverride { Index = entry.Key, Color = (uint)(SKColor)color })),
            Dark = style.Phase.Has(StyleState.Dark),
        };
        return (resolved, new GlyphInk(Colored(style), face.Underline.IfNone(UnderlineStyle.None), face.StrikeThrough.IfNone(StrikeThroughStyle.None),
            face.Background.Bind(style.Color),
            face.Halo.Bind(halo => style.Color(halo.Color).Map(color => (color, halo.Width, halo.Blur)))), style.Type.Case);
    }

    private static Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> Varied(FontVariant variant)
        => variant switch {
            FontVariant.SuperScript => (new Feature(Tag.Parse("sups")), OpenTypeMetricsTag.SuperScriptEmYSize, OpenTypeMetricsTag.SuperScriptEmYOffset, 1f),
            FontVariant.SubScript => (new Feature(Tag.Parse("subs")), OpenTypeMetricsTag.SubScriptEmYSize, OpenTypeMetricsTag.SubScriptEmYOffset, -1f),
            FontVariant.Normal => None,
        };

    private static SKColorF Colored(RoleStyle style) => style.Color(style.Text).IfNone(SKColors.Transparent);


    private static string Cased(string text, TextCase textCase, CultureInfo culture)
        => textCase.Switch(text, written: static held => held, upper: culture.TextInfo.ToUpper, lower: culture.TextInfo.ToLower);

    // --- [RUNS]

    private const int TextPresentation = 0xFE0E;
    private const int EmojiPresentation = 0xFE0F;
    private const char FirstEmoji = '\u231A';
    private const string EmojiScript = "und-Zsye";

    internal static Seq<(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte Level)> Itemize(
        Shaping shaping, string fullText, Seq<(int Start, int Length, TextStyle Style)> styleRuns, Bidi.Result bidi, CultureInfo culture)
        => styleRuns
            .Bind(run => FaceSegments(shaping, fullText, run.Start, run.Length, run.Style, culture))
            .Bind(run => LevelSegments(run.Start, run.Length, run.Style, bidi.Levels))
            .Bind(run => ScriptSegments(fullText, run.Start, run.Length, run.Style)
                .Map(piece => (piece.Start, piece.Length, piece.Style, shaping.Instance(shaping.Typeface(piece.Style), piece.Style), run.Level)))
            .Strict();

    private static Seq<(int Start, int Length, TextStyle Style, byte Level)> LevelSegments(int start, int length, TextStyle style, byte[] levels) {
        if (length <= 0) return [];
        List<(int Start, int Length, TextStyle Style, byte Level)> segments = [];
        int runStart = start;
        byte current = levels[start];
        int end = start + length;
        for (int index = start + 1; index < end; index++) {
            if (levels[index] == current) continue;
            segments.Add((runStart, index - runStart, style, current));
            runStart = index;
            current = levels[index];
        }
        segments.Add((runStart, end - runStart, style, current));
        return toSeq(segments).Strict();
    }

    private static Seq<(int Start, int Length, TextStyle Style)> ScriptSegments(string fullText, int start, int length, TextStyle style) {
        if (length <= 0 || style.ReplacementCharacter is not '\0' || style.Script.IsSome
            || !fullText.AsSpan(start, length).ContainsAnyExceptInRange('\0', '\x7f'))
            return [(start, length, style)];
        List<(int Offset, int Step, int Script)> codePoints = new(length);
        int end = start + length;
        for (int offset = start; offset < end;) {
            int cp = char.IsHighSurrogate(fullText[offset]) && offset + 1 < end && char.IsLowSurrogate(fullText[offset + 1])
                ? char.ConvertToUtf32(fullText[offset], fullText[offset + 1])
                : fullText[offset];
            int step = cp > 0xFFFF ? 2 : 1;
            codePoints.Add((offset, step, UScript.GetScript(cp)));
            offset += step;
        }
        int first = UScript.Common;
        foreach ((int _, int _, int script) in codePoints) {
            if (Specific(script)) {
                first = script;
                break;
            }
        }
        if (first is UScript.Common) return [(start, length, style)];
        bool mixed = false;
        foreach ((int _, int _, int script) in codePoints) {
            if (Specific(script) && script != first) {
                mixed = true;
                break;
            }
        }
        if (!mixed) return [(start, length, style with { Script = Script.Parse(UScript.GetShortName(first)) })];
        List<(int Start, int Length, TextStyle Style)> segments = [];
        int segStart = start;
        int current = first;
        foreach ((int offset, int _, int script) in codePoints) {
            int resolved = Specific(script) ? script : current;
            if (resolved == current) continue;
            segments.Add((segStart, offset - segStart, style with { Script = Script.Parse(UScript.GetShortName(current)) }));
            segStart = offset;
            current = resolved;
        }
        segments.Add((segStart, end - segStart, style with { Script = Script.Parse(UScript.GetShortName(current)) }));
        return toSeq(segments).Strict();

        static bool Specific(int script) => script is not (UScript.Common or UScript.Inherited or UScript.Unknown or UScript.InvalidCode);
    }

    private static Seq<(int Start, int Length, TextStyle Style)> FaceSegments(Shaping shaping, string fullText, int start, int length, TextStyle style, CultureInfo culture) {
        if (length <= 0) return [];
        TextStyle shown = style.ReplacementCharacter is '\0' ? style : style with {
            Fallback = Fallback(shaping, style.ReplacementCharacter.ToString(), style, shaping.HarfBuzzFont(shaping.Typeface(style)), culture),
        };
        if (shown.ReplacementCharacter is not '\0') return [(start, length, shown)];
        Font primary = shaping.HarfBuzzFont(shaping.Typeface(shown));
        ReadOnlySpan<char> slice = fullText.AsSpan(start, length);
        if (!slice.ContainsAnyExceptInRange('\0', (char)(FirstEmoji - 1)) && AllCovered(primary, slice))
            return [(start, length, shown)];
        string sub = fullText.Substring(start, length);
        Seq<(int Start, int End)> graphemes = Graphemes(shaping, sub, culture);
        return toSeq(graphemes.GroupAdjacent(segment => Fallback(shaping, sub[segment.Start..segment.End], shown, primary, culture),
            (face, segments) => (
                Start: start + segments[0].Start,
                Length: segments[^1].End - segments[0].Start,
                Style: face.Map(fallback => shown with { Fallback = fallback }).IfNone(shown)))).Strict();
    }

    private static bool AllCovered(Font font, ReadOnlySpan<char> slice) {
        foreach (Rune rune in slice.EnumerateRunes()) {
            if (!Covered(font, rune)) return false;
        }
        return true;
    }

    private static bool Covered(Font font, Rune rune)
        => font.TryGetGlyph(rune.Value, out uint _) || Rune.IsControl(rune)
            || UChar.HasBinaryProperty(rune.Value, UProperty.Default_Ignorable_Code_Point)
            || UChar.HasBinaryProperty(rune.Value, UProperty.Join_Control);

    private static Option<SKTypeface> Fallback(Shaping shaping, string grapheme, TextStyle style, Font primary, CultureInfo culture) {
        Seq<Rune> runes = toSeq(grapheme.EnumerateRunes()).Strict();
        Seq<int> points = runes.Map(static rune => rune.Value).Strict();
        Seq<(int Point, uint Selector)> variations = points.Zip(points.Tail)
            .Filter(static pair => UChar.HasBinaryProperty(pair.Second, UProperty.Variation_Selector))
            .Map(static pair => (pair.First, (uint)pair.Second)).Strict();
        Option<SKTypeface> presentation = (points.Exists(static point => point is TextPresentation)
                ? None
                : points.Find(static point => UChar.HasBinaryProperty(point, UProperty.Emoji_Presentation) && !UChar.HasBinaryProperty(point, UProperty.Emoji_Component))
                    || points.Zip(points.Tail).Find(static pair => pair.Second is EmojiPresentation).Map(static pair => pair.First)
                    || points.Find(static point => UChar.HasBinaryProperty(point, UProperty.Emoji_Modifier))
                    || points.Find(static point => UChar.HasBinaryProperty(point, UProperty.Emoji_Presentation)))
            .Bind(point => shaping.Covering(style, EmojiScript, point));
        bool nominal = runes.ForAll(rune => Covered(primary, rune));
        if (nominal && variations.IsEmpty && presentation.IsNone) return None;
        if (nominal && !variations.IsEmpty && Exact(primary)) return None;
        Seq<SKTypeface> candidates = presentation.ToSeq() + style.FallbackFamilies.Choose(family =>
            shaping.Matching(family, (SKFontStyleWeight)style.FontWeight, style.FontWidth, style.FontItalic ? SKFontStyleSlant.Italic : SKFontStyleSlant.Upright))
            + (nominal && variations.IsEmpty ? [] : runes.Choose(rune =>
                shaping.Covering(style, style.Language.IfNone(culture).IetfLanguageTag, rune.Value)));
        Seq<(SKTypeface Face, Font Font)> covering = toSeq(candidates.AsEnumerable().Distinct())
            .Map(face => (Face: face, Font: shaping.HarfBuzzFont(face))).Filter(held => runes.ForAll(rune => Covered(held.Font, rune)));
        return (variations.IsEmpty ? None : covering.Find(held => Exact(held.Font)).Map(static held => held.Face))
            || (nominal && presentation.IsNone ? None : covering.Head.Map(static held => held.Face));

        bool Exact(Font font) => variations.ForAll(held => font.TryGetVariationGlyph(held.Point, held.Selector, out uint _));
    }

    internal static Seq<(int Start, int End)> Graphemes(Shaping shaping, string text, CultureInfo culture)
        => text.Length is 0
            ? []
            : toSeq(shaping.GraphemeBreaks(text, culture).Window(2, static pair => (pair[0], pair[1]))).Strict();

    internal static float Width(Seq<Typeset.Run> runs) => runs.Filter(static run => run.Kind is not RunKind.TrailingWhitespace).Sum(static run => run.Width);

    internal static float Alignment(TextAlignment alignment, TextDirection direction)
        => (alignment, direction) switch {
            (TextAlignment.Center, _) => 0.5f,
            (TextAlignment.Right, _) or (TextAlignment.Auto, TextDirection.RTL) => 1f,
            _ => 0f,
        };

    // --- [SHAPES]

    internal static Typeset.Run Shaped(Shaping shaping, string context, int contextOffset, int start, int length, TextStyle style,
        SKTypeface typeface, byte bidiLevel, CultureInfo culture, RunKind kind = RunKind.Normal) {
        Font font = shaping.HarfBuzzFont(typeface);
        HarfBuzzSharp.Buffer buffer = shaping.Buffer;
        TextDirection direction = (bidiLevel & 1) is 1 ? TextDirection.RTL : TextDirection.LTR;
        bool rtl = direction is TextDirection.RTL;
        bool masked = style.ReplacementCharacter is not '\0';
        Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> variant = style.Variant.Filter(_ => !masked).Bind(Varied);
        GlyphInfo[] unfeatured = variant.IsSome ? Shape([.. style.Features]).Infos : [];
        (GlyphInfo[] infos, GlyphPosition[] at) = masked ? Mask() : Shape([.. style.Features + variant.Map(static value => value.Feature).ToSeq()]);
        bool same = variant.IsSome && unfeatured.Select(static info => info.Codepoint).SequenceEqual(infos.Select(static info => info.Codepoint));
        float scale = PerUnit(typeface, style.FontSize);
        (float em, float raised) = (from value in variant
                                    where same
                                    from size in Position(font, value.Size)
                                    from rise in Position(font, value.Offset)
                                    select (Em: PerUnit(typeface, size), Rise: value.Direction * rise * scale)).IfNone((Em: 1f, Rise: 0f));
        int[] clusters = System.Array.ConvertAll(infos, info => start + ((int)info.Cluster - contextOffset));
        float[] natural = [.. at.Select((place, index) => place.XAdvance is 0
            && clusters[index] >= start && clusters[index] < start + length
            && context[contextOffset + (clusters[index] - start)] is '\u2029' ? style.FontSize * 2f / 3f : place.XAdvance * scale * em)];
        int[] edges = [.. Enumerable.Range(0, clusters.Length).Where(index => index is 0 || clusters[index] != clusters[index - 1]), clusters.Length];
        float[] advances = [.. Enumerable.Range(0, edges.Length - 1)
            .Select(group => TensorPrimitives.Sum<float>(natural.AsSpan(edges[group]..edges[group + 1])))];
        float[] snapped = style.Cell.Filter(_ => !masked).Map(cell => System.Array.ConvertAll(advances, advance => advance > 0f
            ? float.Max(1f, MathF.Round(advance / cell, MidpointRounding.ToEven)) * cell : advance)).IfNone(advances);
        float[] pens = [.. SuperEnumerable.Scan(snapped, 0f, (pen, advance) => pen + (advance > 0f ? float.Max(0f, advance + style.LetterSpacing) : 0f))];
        SKPoint[] positions = new SKPoint[infos.Length];
        for (int group = 0; group < advances.Length; group++) {
            float baseX = pens[group] + (snapped[group] - advances[group]) / 2f;
            float dx = 0f;
            float dy = 0f;
            for (int index = edges[group]; index < edges[group + 1]; index++) {
                positions[index] = new SKPoint(
                    baseX + dx + at[index].XOffset * scale * em,
                    -raised + dy - at[index].YOffset * scale * em);
                dx += natural[index];
                dy -= at[index].YAdvance * scale * em;
            }
        }
        float[] carets = BuildCarets();
        int[] unsafeClusters = [.. infos.Zip(clusters).Where(static held => held.First.GlyphFlags.HasFlag(GlyphFlags.UnsafeToBreak)).Select(static held => held.Second).Distinct()];
        using SKFont sized = new(typeface, style.FontSize * em);
        return new Typeset.Run(start, length, style, typeface, bidiLevel,
            System.Array.ConvertAll(infos, static info => (ushort)info.Codepoint),
            positions,
            clusters,
            carets,
            unsafeClusters,
            sized.Metrics, em, raised, kind);

        float[] BuildCarets() {
            float[] map = new float[length + 1];
            if (advances.Length is 0) return map;
            map[length] = rtl ? 0f : pens[^1];
            string runSlice = context.Substring(contextOffset, length);
            Seq<(int Start, int End)> graphemes = Graphemes(shaping, runSlice, culture);
            IEnumerable<int> groups = rtl ? Enumerable.Range(0, advances.Length).Reverse() : Enumerable.Range(0, advances.Length);
            foreach (int group in groups) {
                int cStart = clusters[edges[group]];
                int next = rtl ? group - 1 : group + 1;
                int cEnd = next >= 0 && next < advances.Length ? clusters[edges[next]] : start + length;
                float lead = rtl ? pens[group + 1] : pens[group];
                float trail = rtl ? pens[group] : pens[group + 1];
                int relStart = int.Clamp(cStart - start, 0, length);
                int relEnd = int.Clamp(cEnd - start, relStart, length);
                Seq<(int Start, int End)> inside = graphemes.Filter(g => g.Start >= relStart && g.Start < relEnd).Strict();
                if (inside.Count <= 1) {
                    for (int offset = relStart; offset < relEnd; offset++) map[offset] = lead;
                } else {
                    for (int g = 0; g < inside.Count; g++) {
                        float x = float.Lerp(lead, trail, (float)g / inside.Count);
                        int gEnd = int.Min(inside[g].End, relEnd);
                        for (int offset = inside[g].Start; offset < gEnd; offset++) map[offset] = x;
                    }
                }
            }
            return map;
        }

        (GlyphInfo[] Infos, GlyphPosition[] At) Mask() {
            uint glyph = font.TryGetGlyph(style.ReplacementCharacter, out uint mask) ? mask : 0u;
            string value = context.Substring(contextOffset, length);
            Seq<GlyphInfo> held = Graphemes(shaping, value, culture).Map(grapheme => new GlyphInfo {
                Codepoint = glyph,
                Cluster = (uint)(contextOffset + grapheme.Start),
            }).Strict();
            return ([.. rtl ? held.Rev() : held], [.. Enumerable.Repeat(new GlyphPosition { XAdvance = font.GetHorizontalGlyphAdvance(glyph) }, held.Count)]);
        }

        (GlyphInfo[] Infos, GlyphPosition[] At) Shape(Feature[] features) {
            buffer.Reset();
            buffer.ClusterLevel = ClusterLevel.MonotoneGraphemes;
            buffer.Flags = (contextOffset is 0 ? BufferFlags.BeginningOfText : BufferFlags.Default)
                | (contextOffset + length == context.Length ? BufferFlags.EndOfText : BufferFlags.Default);
            buffer.Direction = rtl ? Direction.RightToLeft : Direction.LeftToRight;
            buffer.Language = shaping.LanguageOf(style.Language.IfNone(culture));
            style.Script.Iter(script => buffer.Script = script);
            buffer.AddUtf16(context, contextOffset, length);
            buffer.GuessSegmentProperties();
            font.Shape(buffer, features);
            return (buffer.GlyphInfos, buffer.GlyphPositions);
        }
    }

    internal static Option<int> Position(Font font, OpenTypeMetricsTag tag) => font.OpenTypeMetrics.TryGetPosition(tag, out int units) ? Some(units) : None;

    internal static float PerUnit(SKTypeface typeface, float size) => size / typeface.UnitsPerEm;

    // --- [OUTLINES]

    internal static SKRect Bounds(Paragraph paragraph, Seq<Typeset.Line> lines)
        => GlyphRuns(paragraph, lines).AsEnumerable().SelectMany(static held => {
            using SKFont font = new(held.Run.Typeface, held.Run.FontSize);
            SKRect[] bounds = new SKRect[held.Run.Glyphs.Length];
            font.GetGlyphWidths(held.Run.Glyphs.Span, [], bounds);
            return bounds.Zip(MemoryMarshal.ToEnumerable(held.Run.Positions))
                .Where(static glyph => !glyph.First.IsEmpty)
                .Select(glyph => SKRect.Create(glyph.First.Location + glyph.Second + held.Origin, glyph.First.Size));
        })
            .DefaultIfEmpty(SKRect.Empty)
            .Aggregate(SKRect.Union);

    internal static SKPath Outline(Typeset set) {
        using SKPathBuilder builder = new();
        set.Glyphs.Iter(held => {
            (Typeset.Run run, SKPoint origin) = held;
            using SKFont font = new(run.Typeface, run.FontSize);
            using SKPath glyphs = font.GetTextPath(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, run.Positions.Span);
            builder.AddPath(glyphs, origin.X, origin.Y);
        });
        return builder.Detach();
    }

    internal static Option<SKTextBlob> Along(Typeset set, SKPath path, float offset) {
        using SKTextBlobBuilder builder = new();
        using SKPathMeasure measure = new(path);
        float length = measure.Length;
        set.PathRuns.Iter(held => {
            using SKPath? along = measure.GetSegment(offset + held.Start, length, startWithMoveTo: true);
            Optional(along).Iter(segment => {
                using SKFont font = new(held.Run.Typeface, held.Run.FontSize);
                builder.AddPathPositionedRun(held.Run.Glyphs.Span, font, held.Advances, held.Offsets, segment);
            });
        });
        return Optional(builder.Build());
    }

    internal static Seq<(Typeset.Run Run, float Start, float[] Advances, SKPoint[] Offsets, float Outset)> PathRuns(Paragraph paragraph, Seq<Typeset.Line> lines) {
        float baseline = lines.Head.Map(static line => line.Y + line.Metrics.Baseline).IfNone(0f);
        return GlyphRuns(paragraph, lines).Map(held => {
            (Typeset.Run run, SKPoint origin) = held;
            float start = run.Origin;
            SKPoint[] offsets = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(at => new SKPoint(at.X - start, at.Y + origin.Y - baseline))];
            float[] advances = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(static at => at.X).Append(start + run.Width).Window(2, static pair => pair[1] - pair[0])];
            float outset = advances.Zip(offsets, (advance, at) => float.Hypot(
                float.Max(float.Abs(run.Metrics.XMin - advance / 2f), float.Abs(run.Metrics.XMax - advance / 2f)),
                float.Max(float.Abs(run.Metrics.Top + at.Y), float.Abs(run.Metrics.Bottom + at.Y)))).Max();
            return (run, origin.X + start, advances, offsets, outset);
        }).Strict();
    }

    internal static Seq<(Typeset.Run Run, SKPoint Origin)> GlyphRuns(Paragraph paragraph, Seq<Typeset.Line> lines)
        => lines.Bind(line => line.Runs
            .Filter(static held => held.Run.Kind is not RunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0)
            .Map(held => (held.Run, new SKPoint(held.X - held.Run.Origin + held.Run.Style.LetterSpacing * paragraph.Lean, line.Y + line.Metrics.Baseline))));

    // --- [DRAWING]

    internal static void Paint(SKCanvas canvas, Typeset set, Inking inking, SKPoint origin, SKColorF tint, PaintCache cache) {
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.Translate(origin);
        _ = inking.Plain.Ground.IsSome || inking.Spans.Exists(static ink => ink.Ground.IsSome) || inking.Selection.IsSome
            ? Grounded(canvas, set, inking, cache)
            : unit;
        set.Glyphs.AsIterable().Iter((held, index) => cache.Blob(held.Run).Iter(blob => {
            GlyphInk ink = inking.Of(held.Run);
            Inked(canvas, set, index, held.Run, ink, ink.InheritsColor ? tint : ink.Color, blob, held.Origin, cache);
        }));
    }

    private static Unit Grounded(SKCanvas canvas, Typeset set, Inking inking, PaintCache cache) {
        Seq<(SKRect Frame, SKColorF Color)> grounds = (
            from line in set.Lines
            from held in line.Runs
            where held.Run.Kind is RunKind.Normal
            from ground in inking.Of(held.Run).Ground.ToSeq()
            select (SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height), ground)).Strict();
        Seq<(SKRect Frame, SKColorF Color)> selected = (
            from selection in inking.Selection.ToSeq()
            where selection.Range.Start < selection.Range.End
            from rect in set.SelectionRects(selection.Range.Start, selection.Range.End)
            select (rect, selection.Color)).Strict();
        return (grounds + selected).Iter(held => canvas.DrawRect(held.Frame, cache.Solid(held.Color, None)));
    }

    private static void Inked(SKCanvas canvas, Typeset set, int index, Typeset.Run run, GlyphInk ink, SKColorF color, SKTextBlob blob, SKPoint at, PaintCache cache) {
        ink.Halo.Iter(halo => canvas.DrawText(blob, at.X, at.Y, cache.GlyphPaint(halo.Color, halo.Width, halo.Blur)));
        canvas.DrawText(blob, at.X, at.Y, cache.GlyphPaint(color));
        _ = run.Kind is RunKind.Normal && run.Width > 0f && (ink.StrikeThrough is not StrikeThroughStyle.None || ink.Underline is not UnderlineStyle.None)
            ? Ruled()
            : unit;

        Unit Ruled() {
            float inset = run.Style.LetterSpacing * set.Paragraph.Lean;
            return cache.TextRules.GetOrAdd((set, index, ink.Underline, ink.StrikeThrough), () => Rules(run, ink, blob, inset)).Iter(rule => {
                float dash = rule.Dashed ? rule.Weight : 0f;
                SKColorF strokeColor = rule.Underline ? ink.UnderlineColor.IfNone(color) : color;
                ink.Halo.Iter(halo => Draw(cache.GlyphPaint(halo.Color, rule.Weight + halo.Width, halo.Blur, dash)));
                Draw(cache.GlyphPaint(strokeColor, rule.Weight, dashLength: dash));

                void Draw(SKPaint paint) => rule.Segments.Iter(segment => canvas.DrawLine(
                    at.X - inset + segment.Start, at.Y + rule.Position, at.X - inset + segment.End, at.Y + rule.Position, paint));
            });
        }
    }

    private static Seq<(float Position, float Weight, bool Dashed, bool Underline, Seq<(float Start, float End)> Segments)> Rules(Typeset.Run run, GlyphInk ink, SKTextBlob blob, float inset) {
        float end = run.Origin + run.Width;
        float thickness = float.Max(1f, run.Metrics.UnderlineThickness ?? 1f);
        float position = float.Max(1f, run.Metrics.UnderlinePosition ?? 0f) - run.Rise;
        Seq<(float Start, float End)> full = [(run.Origin, end)];
        Seq<(float Start, float End)> underline = ink.Underline is UnderlineStyle.Gapped
            ? toSeq(new[] { run.Origin }.Concat(blob.GetIntercepts(position - thickness / 2f, position + thickness)
                .Select((gap, index) => float.Clamp(gap + inset - float.CosPi(index) * thickness, run.Origin, end))).Append(end)
                .Chunk(2)).Choose(static segment => segment is [var start, var finish] && start < finish ? Some((start, finish)) : None).Strict()
            : full;
        return (ink.StrikeThrough is not StrikeThroughStyle.None
                ? Seq((Position: (run.Metrics.StrikeoutPosition ?? 0f) - run.Rise, Weight: float.Max(1f, run.Metrics.StrikeoutThickness ?? 1f),
                    Dashed: false, Underline: false, Segments: full))
                : [])
            + (ink.Underline is not UnderlineStyle.None
                ? Seq((Position: position, Weight: ink.Underline is UnderlineStyle.ImeTargetConverted ? thickness * 2f : thickness,
                    Dashed: ink.Underline is UnderlineStyle.ImeInput, Underline: true, Segments: underline))
                : []);
    }
}
