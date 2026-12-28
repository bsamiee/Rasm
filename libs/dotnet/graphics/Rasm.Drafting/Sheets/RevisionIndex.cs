using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RevisionScheme {
    private RevisionScheme(string letters, int minWidth, int maxWidth, int draftDigits, params Seq<string> stages)
        => (Letters, MinWidth, MaxWidth, DraftDigits, Stages) = (letters, minWidth, maxWidth, draftDigits, stages);

    [Description("Letters that count the revisions, one after another and then in pairs. A scheme without letters counts in digits")]
    public string Letters { get; }
    [Description("Letters or digits of the first revision, the least any has")]
    public int MinWidth { get; }
    public int MaxWidth { get; }
    [Description("Digits of a draft after a point, as in P01.02. There are no drafts without them")]
    public int DraftDigits { get; }
    [Description("Prefix of each stage an issue passes through, blank for a scheme of one stage")]
    public Seq<string> Stages { get; }
    public Option<Clause> Source { get; private init; }

    // --- [PUBLISHED]

    public static readonly RevisionScheme Iso7200 = new("ABCDEFGHJKLMNPQRSTUVWXYZ", 1, 2, 0, "") { Source = Publication.Iso7200.At("5.1.4") };
    public static readonly RevisionScheme AsmeY14 = new("ABCDEFGHJKLMNPRTUVWY", 1, 2, 0, "") { Source = Publication.AsmeY14Part35.At("5.1") };
    public static readonly RevisionScheme Numbers = new("", 1, 3, 0, "") { Source = Publication.Iso7200.At("5.1.4") };
    public static readonly RevisionScheme Preliminary = new("", 2, 2, 2, "P", "C") { Source = Publication.BsEnIso19650Part2.At("UK National Annex") };

    [MethodShape]
    public static Fin<RevisionScheme> Validated(string letters, int minWidth, int maxWidth, int draftDigits, params Seq<string> stages)
        => (Fault.Unless(letters.Length is not 1 && letters.All(char.IsUpper) && stages.ForAll(static stage => stage.All(char.IsLetter)), DraftingReason.Characters, (letters, stages)),
            Fault.Unless(toSeq(letters).Distinct().Count == letters.Length && stages.ForAll(prefix => stages.Count(stage =>
                stage.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) && stage.Length - prefix.Length <= maxWidth - minWidth
                    && stage.Skip(prefix.Length).All(letter => letters.Contains(char.ToUpperInvariant(letter), StringComparison.Ordinal))) is 1), DraftingReason.Repeated, (letters, stages)),
            Fault.Unless(!stages.IsEmpty, DraftingReason.Empty, nameof(Stages)),
            Fault.Unless(minWidth >= 1 && minWidth <= maxWidth && maxWidth <= (letters.Length > 0 ? 5 : 8) && draftDigits is >= 0 and <= 8
                && Names(letters, maxWidth) <= int.MaxValue, DraftingReason.Range, (minWidth, maxWidth, draftDigits)))
            .Apply((_, _, _, _) => new RevisionScheme(letters, minWidth, maxWidth, draftDigits, stages.Strict())).As();

    // --- [FORMS]

    private int Skipped => (int)Names(Letters, MinWidth - 1);
    internal int Count => Letters.Length > 0 ? (int)Names(Letters, MaxWidth) - Skipped : PowerOfTen(MaxWidth) - 1;
    internal int DraftCount => PowerOfTen(DraftDigits) - 1;

    internal string Format(int stage, int ordinal, Option<int> draft)
        => Stages[stage] + (Letters.Length > 0 ? string.Concat(Digits(ordinal + Skipped).Rev()) : Padded(ordinal, MinWidth)) + draft.Map(at => $".{Padded(at, DraftDigits)}").IfNone("");

    internal Option<(int Stage, int Ordinal, Option<int> Draft)> Parse(string text)
        => text.Split('.') switch {
            [var issue] => Issue(issue).Map(static held => (held.Stage, held.Ordinal, Option<int>.None)),
            [var issue, var draft] when draft.Length == DraftDigits =>
                from held in Issue(issue)
                from at in Whole(draft)
                select (held.Stage, held.Ordinal, Some(at)),
            _ => None,
        };

    private Option<(int Stage, int Ordinal)> Issue(string text)
        => Stages.Map(static (stage, index) => (Stage: stage, Index: index))
            .Filter(row => text.StartsWith(row.Stage, StringComparison.OrdinalIgnoreCase) && text.Length - row.Stage.Length is var width && width >= MinWidth && width <= MaxWidth)
            .Choose(row => Ordinal(text[row.Stage.Length..]).Map(ordinal => (row.Index, ordinal))).Head;

    private Option<int> Ordinal(string text)
        => Letters.Length is 0
            ? Whole(text)
            : toSeq(text).Map(letter => Some(Letters.IndexOf(char.ToUpperInvariant(letter), StringComparison.Ordinal)).Filter(static at => at >= 0))
                .Traverse(static digit => digit).As().Map(digits => digits.Fold(0, (total, digit) => total * Letters.Length + digit + 1) - Skipped);

    private static long Names(string letters, int width) => width is 0 ? 0 : (Names(letters, width - 1) + 1) * letters.Length;

    private Seq<char> Digits(int remaining) => remaining <= 0 ? [] : Letters[(remaining - 1) % Letters.Length].Cons(Digits((remaining - 1) / Letters.Length));

    private static Option<int> Whole(string text) => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out int value) ? value : None;

    private static string Padded(int value, int digits) => value.ToString(CultureInfo.InvariantCulture).PadLeft(digits, '0');

    private static int PowerOfTen(int digits) => Enumerable.Repeat(10, digits).Aggregate(1, static (product, ten) => product * ten);
}

public sealed record RevisionIndex : IComparable<RevisionIndex> {
    private RevisionIndex(RevisionScheme scheme, int stage, int ordinal, Option<int> draft) => (Scheme, Stage, Ordinal, Draft) = (scheme, stage, ordinal, draft);

    public RevisionScheme Scheme { get; }
    public int Stage { get; }
    public int Ordinal { get; }
    public Option<int> Draft { get; }

    [MethodShape]
    public static Fin<RevisionIndex> Validated(RevisionScheme scheme, int ordinal, int stage = 0, Option<int> draft = default)
        => (Fault.Unless(ordinal >= 1 && ordinal <= scheme.Count, DraftingReason.Range, ordinal),
            Fault.Unless(stage >= 0 && stage < scheme.Stages.Count, DraftingReason.Range, stage),
            Fault.Unless(draft.ForAll(at => at >= 1 && at <= scheme.DraftCount), DraftingReason.Range, draft))
            .Apply((_, _, _) => new RevisionIndex(scheme, stage, ordinal, draft)).As();

    public static Fin<RevisionIndex> Read(RevisionScheme scheme, string text)
        => scheme.Parse(text).ToFin(Fault.Of(DraftingReason.Unreadable, text)).Bind(held => Validated(scheme, held.Ordinal, held.Stage, held.Draft));

    // --- [SUCCESSION]

    public Fin<RevisionIndex> Next() => Draft.IsSome ? new RevisionIndex(Scheme, Stage, Ordinal, None) : Advance(1);
    public Fin<RevisionIndex> Previous() => Advance(-1);
    public Fin<RevisionIndex> Advance(int steps) => Validated(Scheme, int.CreateSaturating((long)Ordinal + steps), Stage);

    public Fin<RevisionIndex> NextDraft() => Draft.Match(Some: at => Validated(Scheme, Ordinal, Stage, at + 1), None: () => Validated(Scheme, Ordinal + 1, Stage, 1));
    public Fin<RevisionIndex> NextStage() => Validated(Scheme, 1, Stage + 1);

    // --- [ORDER]

    public int CompareTo(RevisionIndex? other)
        => other is null ? 1
            : (Stage, Ordinal, Draft.IfNone(int.MaxValue)).CompareTo((other.Stage, other.Ordinal, other.Draft.IfNone(int.MaxValue))) is var order and not 0 ? order
            : string.CompareOrdinal(ToString(), other.ToString());

    public static bool operator <(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) < 0;
    public static bool operator <=(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) <= 0;
    public static bool operator >(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) > 0;
    public static bool operator >=(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) >= 0;

    public override string ToString() => Scheme.Format(Stage, Ordinal, Draft);
}

public sealed record RevisionEntry(RevisionIndex Index, LocalDate Date, string Description, Option<string> Approval = default, Option<string> Zone = default);

public sealed record RevisionTableForm {
    private RevisionTableForm(string title, UnitsNet.Length rowHeight, Seq<(string Heading, UnitsNet.Length Width, LabelAnchor Anchor, Func<RevisionEntry, Option<string>> Text)> columns)
        => (Title, RowHeight, Columns) = (title, rowHeight, columns);

    public string Title { get; }
    public UnitsNet.Length RowHeight { get; }
    public Seq<(string Heading, UnitsNet.Length Width, LabelAnchor Anchor, Func<RevisionEntry, Option<string>> Text)> Columns { get; }
    public UnitsNet.Length Width => Columns.Fold(UnitsNet.Length.Zero, static (total, column) => total + column.Width);
    public Option<Clause> Source { get; private init; }

    public static Fin<RevisionTableForm> AsmeY14(UnitsNet.Length description, bool zoned = true) {
        Seq<(string Heading, UnitsNet.Length Width, LabelAnchor Anchor, Func<RevisionEntry, Option<string>> Text)> columns = [
            ("ZONE", UnitsNet.Length.FromInches(0.6m), LabelAnchor.Center, static revision => revision.Zone),
            ("REV", UnitsNet.Length.FromInches(0.4m), LabelAnchor.Center, static revision => revision.Index.ToString()),
            ("DESCRIPTION", description, LabelAnchor.Left, static revision => revision.Description),
            ("DATE", UnitsNet.Length.FromInches(1.2m), LabelAnchor.Center, static revision => LocalDatePattern.Iso.Format(revision.Date)),
            ("APPROVED", UnitsNet.Length.FromInches(1.2m), LabelAnchor.Center, static revision => revision.Approval),
        ];
        return Validated("REVISION HISTORY", UnitsNet.Length.FromInches(0.25m), zoned ? columns : columns.Tail)
            .Map(static form => form with { Source = Publication.AsmeY14Part1.At("Fig. 7-1") });
    }

    [MethodShape]
    public static Fin<RevisionTableForm> Validated(string title, UnitsNet.Length rowHeight, Seq<(string Heading, UnitsNet.Length Width, LabelAnchor Anchor, Func<RevisionEntry, Option<string>> Text)> columns)
        => (Fault.Unless(SheetBounds.Positive(rowHeight), DraftingReason.Range, rowHeight),
            Fault.Unless(!columns.IsEmpty, DraftingReason.Empty, nameof(Columns)),
            columns.Map(static (column, index) => Fault.Unless(SheetBounds.Positive(column.Width), DraftingReason.Range, column.Width, index)).Traverse(static held => held).As())
            .Apply((_, _, _) => new RevisionTableForm(title, rowHeight, columns.Strict())).As();

    // --- [MARKS]

    internal DrawingMarks Marks(Seq<RevisionEntry> revisions, StyleMetrics style) {
        StrokeStyle thin = style.Lines.Narrow;
        SheetBounds Cell(UnitsNet.Length left, UnitsNet.Length width, int row) => new(left, RowHeight * -(row + 1), left + width, RowHeight * -row);
        UnitsNet.Length height = UnitMath.Min(style.Height, RowHeight / 2);
        Seq<UnitsNet.Length> lefts = Columns.Scan(UnitsNet.Length.Zero, static (at, column) => at + column.Width).Strict();
        Seq<(SheetBounds Area, Option<string> Text, LabelAnchor Anchor)> cells =
            (Area: Cell(UnitsNet.Length.Zero, Width, 0), Text: Some(Title), Anchor: LabelAnchor.Center)
                .Cons(Columns.Map((column, index) => (Area: Cell(lefts[index], column.Width, 1), Text: Some(column.Heading), Anchor: LabelAnchor.Center)))
            + revisions.Map((revision, row) => Columns.Map((column, index) => (
                Area: Cell(lefts[index], column.Width, row + 2), Text: column.Text(revision), column.Anchor))).Flatten();
        return new(
            cells.Map(cell => (thin, cell.Area.Outline)),
            cells.Choose(cell => cell.Text.Filter(static text => text.Length > 0).Map(text => style.Written(text, cell.Area, cell.Area.Center.Y, height, cell.Anchor))));
    }
}
