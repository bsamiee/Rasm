using System.Buffers;
using System.Globalization;
using System.Text;
using Meziantou.Framework;

namespace Rasm.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Justification {
    internal const int Kashida = 0x0640;
    private const float SpaceGrowth = 0.5f;
    private const float ShortestJoin = 0.25f;

    internal static Seq<GlyphRun> Widened(Seq<GlyphRun> runs, string text, float extra, Option<float> kashidaShare) {
        Seq<(GlyphRun Run, int Index)> written = runs.Map(static (run, index) => (Run: run, Index: index))
            .Filter(static held => held.Run is { Kind: RunKind.Normal, IsTab: false }).Strict();
        int last = written.Map(static held => held.Run.End).Max(0);
        Seq<(int Run, int At, float Width)> spaces = written.Bind(held => toSeq(Range(held.Run.Start + 1, held.Run.Length)).Choose(at
            => char.GetUnicodeCategory(text[at - 1]) is UnicodeCategory.SpaceSeparator ? Some((held.Index, at, float.Abs(held.Run.Caret(at) - held.Run.Caret(at - 1))))
                : at < last && held.Run.Cuts(at) && Unspaced(text, at) ? Some((held.Index, at, 0f))
                : None)).Strict();
        Seq<(int Run, int At, int Rank)> joins = written.Filter(static held => !held.Run.Joins.IsEmpty && held.Run.Typeface.ContainsGlyph(Kashida))
            .Bind(held => toSeq(held.Run.Joins.ToArray()
                .Where(at => at > held.Run.Start && at < held.Run.End)
                .GroupBy(at => text.AsSpan(held.Run.Start..at).LastIndexOf(' '))
                .Select(word => word.Select(at => (held.Index, at, Rank(text, at))).OrderBy(static join => join.Item3).ThenByDescending(static join => join.at).First()))).Strict();
        float size = runs.Map(static run => run.Size).Max(0f);
        float elongation = joins.IsEmpty ? 0f
            : spaces.IsEmpty ? extra
            : kashidaShare.Map(share => share * extra)
                .IfNone(() => float.Clamp(extra - spaces.Sum(static space => space.Width) * SpaceGrowth, 0f, joins.Count * size));
        Seq<(int Run, int At, int Rank)> elongated = toSeq(joins.OrderBy(static join => join.Rank)).Take((int)float.Ceiling(elongation / (size * ShortestJoin))).Strict();
        ILookup<int, (int At, float Width, bool Joined)> gaps = (spaces.Map(space => (space.Run, Gap: (space.At, (extra - elongation) / spaces.Count, false)))
            + elongated.Map(join => (join.Run, Gap: (join.At, elongation / elongated.Count, true)))).ToLookup(static held => held.Run, static held => held.Gap);
        return runs.Map((run, index) => run.Widened(toSeq(gaps[index]))).Strict();
    }

    private static bool Unspaced(string text, int at) {
        return Rune.DecodeLastFromUtf16(text.AsSpan(..at), out Rune before, out _) is OperationStatus.Done && Stands(before)
            && Rune.DecodeFromUtf16(text.AsSpan(at..), out Rune after, out _) is OperationStatus.Done && Stands(after);

        static bool Stands(Rune letter)
            => UnicodeProperties.GetLineBreakClass(letter.Value) is UnicodeLineBreakClass.Ideographic or UnicodeLineBreakClass.ConditionalJapaneseStarter
                or UnicodeLineBreakClass.ComplexContext;
    }

    private static int Rank(string text, int at) {
        UnicodeJoiningGroup before = toSeq(Range(1, at)).Map(step => at - step).Find(index => !Transparent(index)).Map(Group).IfNone(UnicodeJoiningGroup.NoJoiningGroup);
        bool final = Type(at) is UnicodeJoiningType.RightJoining
            || toSeq(Range(at + 1, text.Length - at - 1)).Find(index => !Transparent(index)).ForAll(index => Type(index) is UnicodeJoiningType.NonJoining);
        return (before, Group(at), final) switch {
            (UnicodeJoiningGroup.Seen or UnicodeJoiningGroup.Sad, _, _) => 0,
            (_, UnicodeJoiningGroup.TehMarbuta or UnicodeJoiningGroup.Heh or UnicodeJoiningGroup.Dal, true) => 1,
            (_, UnicodeJoiningGroup.Alef or UnicodeJoiningGroup.Tah or UnicodeJoiningGroup.Lam or UnicodeJoiningGroup.Kaf or UnicodeJoiningGroup.Gaf, true) => 2,
            (_, UnicodeJoiningGroup.Reh or UnicodeJoiningGroup.Yeh or UnicodeJoiningGroup.FarsiYeh, true) => 3,
            (_, UnicodeJoiningGroup.Waw or UnicodeJoiningGroup.Ain or UnicodeJoiningGroup.Qaf or UnicodeJoiningGroup.Feh, true) => 4,
            (_, _, true) => 5,
            (_, _, false) => 6,
        };

        UnicodeJoiningGroup Group(int index) => UnicodeProperties.GetJoiningGroup(text[index]);
        UnicodeJoiningType Type(int index) => UnicodeProperties.GetJoiningType(text[index]);
        bool Transparent(int index) => Type(index) is UnicodeJoiningType.Transparent;
    }
}
