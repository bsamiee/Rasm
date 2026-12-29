using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Meziantou.Framework;
using SuperLinq;

namespace Rasm.Unicode;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class VisualOrder {
    private enum LetterForm { Isolated, Final, Initial, Medial }

    private readonly record struct Character(int Start, int End, string Shown, bool EndsLine);

    private static readonly FrozenDictionary<(string Letters, LetterForm Form), string> s_forms =
        Seq(UnicodeBlocks.ArabicPresentationFormsA, UnicodeBlocks.ArabicPresentationFormsB)
            .Bind(static block => toSeq(Enumerable.Sequence(block.Range.Start, block.Range.End, 1)))
            .Choose(Presented)
            .ToFrozenDictionary(static row => (row.Letters, row.Form), static row => row.Shown);

    public static string Of(string text, CultureInfo culture, TextDirection direction = TextDirection.Auto) {
        Bidi bidi = new(text, culture, direction);
        LanguageExt.HashSet<int> starts = toHashSet(TextBoundaries.Graphemes(text));
        return string.Concat(Shaped(text, bidi).AsEnumerable()
            .Segment(character => starts.Contains(character.Start) && character.Shown.Length > 0)
            .Segment(static (_, before, _) => before[0].EndsLine)
            .Select(line => Ordered(toSeq(line).Strict(), bidi)));
    }

    public static Seq<T> Of<T>(Seq<T> logical, Func<T, byte> levelOf) {
        if (logical.ForAll(item => levelOf(item) is 0))
            return logical;
        int[] visual = new int[logical.Count];
        UnicodeBidi.GetVisualOrder([.. logical.Map(levelOf)], visual);
        return toSeq(visual).Map(index => logical[index]).Strict();
    }

    private static string Ordered(Seq<IReadOnlyList<Character>> line, Bidi bidi) {
        (Seq<IReadOnlyList<Character>> ends, Seq<IReadOnlyList<Character>> cells) = line.Partition(static cell => cell[0].EndsLine);
        Bidi levels = cells.IsEmpty ? bidi : bidi.Line(cells[0][0].Start, cells[^1][^1].End);
        return string.Concat((Of(cells, cell => levels.LevelAt(cell[0].Start)) + ends)
            .Bind(static cell => toSeq(cell)).Map(static character => character.Shown));
    }

    // --- [LETTERS]

    private static Seq<Character> Shaped(string text, Bidi bidi) {
        Seq<Rune> runes = toSeq(text.EnumerateRunes()).Strict();
        Seq<(Rune Rune, int At)> placed = runes.Zip(runes.Scan(0, static (at, rune) => at + rune.Utf16SequenceLength), static (rune, at) => (Rune: rune, At: at)).Strict();
        Seq<(Rune Rune, int At, UnicodeJoiningType Joining)> letters = placed
            .Map(static row => (row.Rune, row.At, Joining: UnicodeProperties.GetJoiningType(row.Rune.Value)))
            .Filter(static row => row.Joining is not UnicodeJoiningType.Transparent).Strict();
        Seq<(bool Joined, bool Ligated)> edges = [default, .. letters.Zip(letters.Tail, static (first, next) =>
            (first.Joining is UnicodeJoiningType.DualJoining or UnicodeJoiningType.LeftJoining or UnicodeJoiningType.JoinCausing
             && next.Joining is UnicodeJoiningType.DualJoining or UnicodeJoiningType.RightJoining or UnicodeJoiningType.JoinCausing,
             Ligates(first.Rune.Value, next.Rune.Value))), default];
        HashMap<int, string> shapes = toHashMap(letters.Map((letter, index) => (letter.At, (edges[index], edges[index + 1]) switch {
            ( { Ligated: true }, _) => "",
            (var before, { Ligated: true }) => Shape(string.Create(CultureInfo.InvariantCulture, $"{letter.Rune}{letters[index + 1].Rune}"), before.Joined, after: false),
            (var before, var after) => Shape(letter.Rune.ToString(), before.Joined, after.Joined),
        })));
        return placed.Map(row => new Character(
            row.At,
            row.At + row.Rune.Utf16SequenceLength,
            UnicodeProperties.IsDefaultIgnorable(row.Rune.Value) ? ""
                : Bidi.Direction(bidi.LevelAt(row.At)) is TextDirection.RightToLeft && UnicodeProperties.TryGetBidiMirroringGlyph(row.Rune.Value, out int mirrored)
                    ? char.ConvertFromUtf32(mirrored)
                    : shapes.Find(row.At).IfNone(() => row.Rune.ToString()),
            UnicodeProperties.GetBidiClass(row.Rune.Value) is UnicodeBidirectionalCategory.ParagraphSeparator
                || UnicodeProperties.GetLineBreakClass(row.Rune.Value) is UnicodeLineBreakClass.MandatoryBreak)).Strict();
    }

    private static string Shape(string letters, bool before, bool after)
        => s_forms.GetValueOrDefault((letters, (before, after) switch {
            (false, false) => LetterForm.Isolated,
            (true, false) => LetterForm.Final,
            (false, true) => LetterForm.Initial,
            (true, true) => LetterForm.Medial,
        }), letters);

    private static bool Ligates(int first, int next)
        => UnicodeProperties.GetJoiningGroup(first) is UnicodeJoiningGroup.Lam && UnicodeProperties.GetJoiningGroup(next) is UnicodeJoiningGroup.Alef;

    private static Option<(string Letters, LetterForm Form, string Shown)> Presented(int code)
        => Meziantou.Framework.Unicode.GetCharacterInfo(new Rune(code))?.DecompositionMapping?.Split(' ') is [var tag, .. var held]
            && Enum.TryParse(tag.AsSpan().Trim("<>"), ignoreCase: true, out LetterForm form)
            && toSeq(held).Map(static letter => int.Parse(letter, NumberStyles.HexNumber, CultureInfo.InvariantCulture)).Strict() is var letters
            && (letters.Count is 1 || (letters.Count is 2 && Ligates(letters[0], letters[1])))
                ? Some((string.Concat(letters.Map(char.ConvertFromUtf32)), form, char.ConvertFromUtf32(code)))
                : None;
}
