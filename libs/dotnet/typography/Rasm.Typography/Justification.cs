using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Meziantou.Framework;

namespace Rasm.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Justification {
    internal static Seq<GlyphRun> Widened(Seq<GlyphRun> runs, string text, float extra, ParagraphStyle style) {
        Seq<(GlyphRun Run, int Index)> written = runs.Map(static (run, index) => (Run: run, Index: index))
            .Filter(static held => held.Run is { Kind: RunKind.Normal, IsTab: false }).Strict();
        int last = written.Map(static held => held.Run.End).Max(0);
        List<(int Run, int At, float Width)> spaces = [];
        List<(int Run, int At, int Rank)> joins = [];
        foreach ((GlyphRun run, int index) in written) {
            List<(int At, int Point, UnicodeJoiningType Type, int Word)> letters = [];
            int word = run.Start;
            int at = run.Start;
            foreach (Rune letter in text.AsSpan(run.Start..run.End).EnumerateRunes()) {
                int end = at + letter.Utf16SequenceLength;
                if (Rune.GetUnicodeCategory(letter) is UnicodeCategory.SpaceSeparator)
                    spaces.Add((index, end, float.Abs(run.Caret(end) - run.Caret(at))));
                else if (end < last && Stands(letter) && Rune.TryGetRuneAt(text, end, out Rune next) && Stands(next) && run.Cuts(end))
                    spaces.Add((index, end, 0f));
                if (run.Kashida.IsSome && UnicodeProperties.GetJoiningType(letter.Value) is not UnicodeJoiningType.Transparent and var type) {
                    word = type is UnicodeJoiningType.NonJoining ? at : word;
                    letters.Add((at, letter.Value, type, word));
                }

                at = end;
            }

            if (run.Kashida.ToNullable() is { } mark)
                joins.AddRange(letters.Index().Join(mark.Stops, static held => held.Item.At, static stop => stop, static (held, _) => held)
                    .Where(static held => held.Index > 0).GroupBy(static held => held.Item.Word)
                    .Select(segment => segment.Select(held => (Run: index, held.Item.At, Rank: Rank(
                        UnicodeProperties.GetJoiningGroup(letters[held.Index - 1].Point), UnicodeProperties.GetJoiningGroup(held.Item.Point),
                        held.Item.Type is UnicodeJoiningType.RightJoining || held.Index + 1 == letters.Count || letters[held.Index + 1].Type is UnicodeJoiningType.NonJoining)))
                        .MinBy(static candidate => (candidate.Rank, -candidate.At))));
        }

        float size = runs.Map(static run => run.Size).Max(0f);
        float elongation = joins.Count is 0 ? 0f
            : spaces.Count is 0 ? extra
            : style.KashidaShare.Map(share => share * extra)
                .IfNone(() => float.Clamp(extra - spaces.Sum(static space => space.Width) * style.SpaceStretch, 0f, joins.Count * size));
        int count = elongation <= 0f ? 0 : style.MinimumKashidaEm is 0f ? joins.Count : int.CreateSaturating(float.Ceiling(elongation / (size * style.MinimumKashidaEm)));
        Seq<(int Run, int At, int Rank)> elongated = toSeq(joins.OrderBy(static join => join.Rank)).Take(count).Strict();
        ILookup<int, (int At, float Width, bool Joined)> gaps = (toSeq(spaces).Map(space => (space.Run, Gap: (space.At, (extra - elongation) / spaces.Count, false)))
            + elongated.Map(join => (join.Run, Gap: (join.At, elongation / elongated.Count, true)))).ToLookup(static held => held.Run, static held => held.Gap);
        return runs.Map((run, index) => run.Widened(toSeq(gaps[index]))).Strict();
    }

    private static bool Stands(Rune letter)
        => UnicodeProperties.GetLineBreakClass(letter.Value) is UnicodeLineBreakClass.Ideographic or UnicodeLineBreakClass.ConditionalJapaneseStarter
            or UnicodeLineBreakClass.ComplexContext;

    private static int Rank(UnicodeJoiningGroup before, UnicodeJoiningGroup after, bool final)
        => (before, after, final) switch {
            (UnicodeJoiningGroup.Seen or UnicodeJoiningGroup.Sad, _, _) => 0,
            (_, UnicodeJoiningGroup.TehMarbuta or UnicodeJoiningGroup.Heh or UnicodeJoiningGroup.Dal, true) => 1,
            (_, UnicodeJoiningGroup.Alef or UnicodeJoiningGroup.Tah or UnicodeJoiningGroup.Lam or UnicodeJoiningGroup.Kaf or UnicodeJoiningGroup.Gaf, true) => 2,
            (_, UnicodeJoiningGroup.Reh or UnicodeJoiningGroup.Yeh or UnicodeJoiningGroup.FarsiYeh, true) => 3,
            (_, UnicodeJoiningGroup.Waw or UnicodeJoiningGroup.Ain or UnicodeJoiningGroup.Qaf or UnicodeJoiningGroup.Feh, true) => 4,
            (_, _, true) => 5,
            (_, _, false) => 6,
        };
}
