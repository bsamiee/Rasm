using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Meziantou.Framework;

namespace Rasm.Unicode;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VisualOrder {
    private enum LetterForm { Isolated, Final, Initial, Medial }

    private static readonly FrozenDictionary<(int First, int Next, LetterForm Form), int> s_forms =
        Seq(UnicodeBlocks.ArabicPresentationFormsA, UnicodeBlocks.ArabicPresentationFormsB)
            .Bind(static block => toSeq(Enumerable.Sequence(block.Range.Start, block.Range.End, 1)))
            .Choose(Presented).ToFrozenDictionary(static row => row.Key, static row => row.Code);

    public static string Of(string text, CultureInfo culture, TextDirection direction = TextDirection.Auto) {
        Bidi bidi = new(text, culture, direction);
        if (bidi.LeftToRight && (Ascii.IsValid(text) || !text.EnumerateRunes().Any(static rune => UnicodeProperties.IsDefaultIgnorable(rune.Value))))
            return text;
        Seq<int> ends = TextBoundaries.Ends(text, EndsLine);
        return string.Concat(0.Cons(ends).Zip(ends, (start, end) => Ordered(text, bidi, start, end)));
    }

    public static Seq<T> Of<T>(Seq<T> logical, Func<T, byte> levelOf) {
        if (logical.Count < 2)
            return logical;
        byte[] levels = [.. logical.Map(levelOf)];
        if (!levels.AsSpan().ContainsAnyExcept((byte)0))
            return logical;
        int[] visual = new int[levels.Length];
        UnicodeBidi.GetVisualOrder(levels, visual);
        return toSeq(visual.Select(index => logical[index])).Strict();
    }

    private static bool EndsLine(string text, int index) => TextBoundaries.IsHardBreak(text, index) || Bidi.Separator(text, index);

    private static string Ordered(string text, Bidi bidi, int start, int end) {
        int last = end;
        while (last > start && EndsLine(text, last - 1))
            last--;
        Bidi line = bidi.Line(start, last);
        ReadOnlySpan<char> content = text.AsSpan(start..last);
        List<(int At, int Length, byte Level)> cells = [];
        char[] shaped = new char[content.Length];
        int offset = 0;
        (bool joined, bool ligated) = (false, false);
        foreach (System.Range cell in Meziantou.Framework.Unicode.EnumerateGraphemeClusters(content)) {
            int before = offset;
            bool attached = ligated && cells.Count > 0;
            int at = cell.Start.Value;
            byte level = line.LevelAt(start + at);
            foreach (Rune rune in content[cell].EnumerateRunes()) {
                at += rune.Utf16SequenceLength;
                int code = rune.Value;
                UnicodeJoiningType joining = UnicodeProperties.GetJoiningType(code);
                if (joining is not UnicodeJoiningType.Transparent) {
                    int next = joining is UnicodeJoiningType.DualJoining or UnicodeJoiningType.LeftJoining or UnicodeJoiningType.JoinCausing ? Next(content[at..]) : 0;
                    bool joins = UnicodeProperties.GetJoiningType(next) is UnicodeJoiningType.DualJoining or UnicodeJoiningType.RightJoining or UnicodeJoiningType.JoinCausing;
                    int pair = next is 0 ? 0 : s_forms.GetValueOrDefault((code, next, joined ? LetterForm.Final : LetterForm.Isolated));
                    code = ligated ? -1 : pair > 0 ? pair : s_forms.GetValueOrDefault((code, 0, (joined, joins) switch {
                        (false, false) => LetterForm.Isolated,
                        (true, false) => LetterForm.Final,
                        (false, true) => LetterForm.Initial,
                        (true, true) => LetterForm.Medial,
                    }), code);
                    (joined, ligated) = (joins, pair > 0);
                }

                if (code >= 0 && (!UnicodeProperties.IsDefaultIgnorable(code) || (offset > before && Modifies(code, text, start + cell.Start.Value))))
                    offset += new Rune(Bidi.Direction(level) is TextDirection.RightToLeft && UnicodeProperties.TryGetBidiMirroringGlyph(code, out int mirror) ? mirror : code)
                        .EncodeToUtf16(shaped.AsSpan(offset));
            }

            if (attached)
                cells[^1] = cells[^1] with { Length = offset - cells[^1].At };
            else if (offset > before)
                cells.Add((before, offset - before, level));
        }

        Seq<(int At, int Length, byte Level)> visual = Of(toSeq(cells), static cell => cell.Level);
        return string.Create(offset + end - last, (Cells: visual, Text: shaped, Tail: text.AsMemory(last..end)), static (target, input) => {
            foreach ((int at, int length, _) in input.Cells) {
                input.Text.AsSpan(at, length).CopyTo(target);
                target = target[length..];
            }

            input.Tail.Span.CopyTo(target);
        });
    }

    private static bool Modifies(int code, string text, int start)
        => UnicodeProperties.HasBinaryProperty(code, UnicodeBinaryProperty.VariationSelector)
            || (UnicodeProperties.HasBinaryProperty(code, UnicodeBinaryProperty.EmojiComponent) && Rune.TryGetRuneAt(text, start, out Rune head)
                && UnicodeProperties.HasBinaryProperty(head.Value, UnicodeBinaryProperty.Emoji));

    private static int Next(ReadOnlySpan<char> rest) {
        foreach (Rune rune in rest.EnumerateRunes())
            if (UnicodeProperties.GetJoiningType(rune.Value) is not UnicodeJoiningType.Transparent)
                return rune.Value;
        return 0;
    }

    private static Option<((int First, int Next, LetterForm Form) Key, int Code)> Presented(int code)
        => Meziantou.Framework.Unicode.GetCharacterInfo(new Rune(code))?.DecompositionMapping?.Split(' ') is [var tag, .. var held]
            && Enum.TryParse(tag.AsSpan().Trim("<>"), ignoreCase: true, out LetterForm form)
            && toSeq(held).Map(static letter => int.Parse(letter, NumberStyles.HexNumber, CultureInfo.InvariantCulture)).Strict() is var letters
            && (letters.Count is 1 || (letters.Count is 2 && UnicodeProperties.GetJoiningGroup(letters[0]) is UnicodeJoiningGroup.Lam
                && UnicodeProperties.GetJoiningGroup(letters[1]) is UnicodeJoiningGroup.Alef))
                ? Some(((letters[0], letters.Count is 2 ? letters[1] : 0, form), code))
                : None;
}
