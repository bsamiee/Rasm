using System.Globalization;
using Meziantou.Framework;

namespace Rasm.Skia.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Justification {
    private const float SpaceGrowth = 0.5f;
    private const float ShortestJoin = 0.25f;

    internal static Seq<Typeset.Run> Widened(Seq<Typeset.Run> runs, string text, float extra) {
        Seq<(Typeset.Run Run, int Index)> written = runs.Map(static (run, index) => (Run: run, Index: index))
            .Filter(static held => held.Run is { Kind: RunKind.Normal, IsTab: false }).Strict();
        Seq<(int Run, int At, float Width)> spaces = written.Bind(held => toSeq(Range(held.Run.Start, held.Run.Length))
            .Filter(at => char.GetUnicodeCategory(text[at]) is UnicodeCategory.SpaceSeparator)
            .Map(at => (held.Index, at + 1, float.Abs(held.Run.Caret(at + 1) - held.Run.Caret(at))))).Strict();
        Seq<(int Run, int At, int Rank)> joins = written.Bind(held => toSeq(held.Run.Joins.ToArray()
            .Where(at => at > held.Run.Start && at < held.Run.End)
            .GroupBy(at => text.AsSpan(held.Run.Start..at).LastIndexOf(' '))
            .Select(word => word.Select(at => (held.Index, at, Rank(text, at))).OrderBy(static join => join.Item3).ThenByDescending(static join => join.at).First()))).Strict();
        float size = runs.Map(static run => run.FontSize).Max(0f);
        float elongation = joins.IsEmpty ? 0f : spaces.IsEmpty ? extra
            : float.Clamp(extra - spaces.Sum(static space => space.Width) * SpaceGrowth, 0f, joins.Count * size);
        Seq<(int Run, int At, int Rank)> elongated = toSeq(joins.OrderBy(static join => join.Rank)).Take((int)float.Ceiling(elongation / (size * ShortestJoin))).Strict();
        ILookup<int, (int At, float Width, bool Joined)> gaps = (spaces.Map(space => (space.Run, Gap: (space.At, (extra - elongation) / spaces.Count, false)))
            + elongated.Map(join => (join.Run, Gap: (join.At, elongation / elongated.Count, true)))).ToLookup(static held => held.Run, static held => held.Gap);
        return runs.Map((run, index) => run.Widened(toSeq(gaps[index]))).Strict();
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
