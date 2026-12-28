using System.Collections.Generic;
using System.Globalization;
using NodaTime;
using NodaTime.Text;
using Rasm.Drafting.Annotation;
using UnitsNet;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record RevisionScheme {
    public sealed record Lettered : RevisionScheme {
        private Lettered(string symbols, int maxLetters) => (Symbols, MaxLetters) = (symbols, maxLetters);

        public string Symbols { get; }
        public int MaxLetters { get; }

        internal static Lettered Published(string symbols, int maxLetters, Clause source) => new(symbols, maxLetters) { Source = source };

        [MethodShape]
        public static Fin<Lettered> Validated(string symbols, int maxLetters)
            => (Fault.Unless(symbols.Length > 1 && symbols.All(char.IsUpper), DraftingReason.Characters, symbols),
                Fault.Unless(toHashSet(symbols).Count == symbols.Length, DraftingReason.Repeated, symbols),
                Fault.Unless(maxLetters is >= 1 and <= 5, DraftingReason.Range, maxLetters))
                .Apply((_, _, _) => new Lettered(symbols, maxLetters)).As();
    }

    public sealed record Numbered : RevisionScheme {
        private Numbered(Seq<string> stages, int minDigits, int maxDigits, int draftDigits)
            => (Stages, MinDigits, MaxDigits, DraftDigits) = (stages, minDigits, maxDigits, draftDigits);

        public Seq<string> Stages { get; }
        public int MinDigits { get; }
        public int MaxDigits { get; }
        public int DraftDigits { get; }

        internal static Numbered Published(Seq<string> stages, int minDigits, int maxDigits, int draftDigits, Clause source)
            => new(stages, minDigits, maxDigits, draftDigits) { Source = source };

        [MethodShape]
        public static Fin<Numbered> Validated(Seq<string> stages, int minDigits, int maxDigits, int draftDigits)
            => (Fault.Unless(!stages.IsEmpty, DraftingReason.Empty, nameof(Stages)),
                Fault.Unless(stages.ForAll(static stage => stage.All(char.IsLetter)), DraftingReason.Characters, stages),
                Fault.Unless(stages.Distinct().Count == stages.Count, DraftingReason.Repeated, stages),
                Fault.Unless(minDigits >= 1 && minDigits <= maxDigits && maxDigits <= 8 && draftDigits is >= 0 and <= 8, DraftingReason.Range, (minDigits, maxDigits, draftDigits)))
                .Apply((_, _, _, _) => new Numbered(stages.Strict(), minDigits, maxDigits, draftDigits)).As();
    }

    public Option<Clause> Source { get; private init; }

    // --- [PUBLISHED]

    public static readonly Lettered Iso7200 = Lettered.Published("ABCDEFGHJKLMNPQRSTUVWXYZ", 2, Publication.Iso7200.At("5.1.4"));
    public static readonly Lettered AsmeY14 = Lettered.Published("ABCDEFGHJKLMNPRTUVWY", 2, Publication.AsmeY14Part35.At("5.1"));
    public static readonly Numbered Numbers = Numbered.Published([""], 1, 3, 0, Publication.Iso7200.At("5.1.4"));
    public static readonly Numbered Preliminary = Numbered.Published(["P", "C"], 2, 2, 2, Publication.BsEnIso19650Part2.At("UK National Annex"));

    // --- [FORMS]

    internal int Count
        => this switch {
            Lettered letters => Enumerable.Range(0, letters.MaxLetters).Aggregate(0, (total, _) => (total + 1) * letters.Symbols.Length),
            Numbered numbers => PowerOfTen(numbers.MaxDigits) - 1,
        };

    internal int StageCount => this is Numbered numbers ? numbers.Stages.Count : 1;
    internal int DraftCount => this is Numbered { DraftDigits: > 0 and var digits } ? PowerOfTen(digits) - 1 : 0;

    internal string Format(int stage, int ordinal, Option<int> draft)
        => this switch {
            Lettered letters => string.Concat(Digits(letters.Symbols, ordinal).Rev()),
            Numbered numbers => string.Create(CultureInfo.InvariantCulture, $"{numbers.Stages[stage]}{Padded(ordinal, numbers.MinDigits)}")
                + draft.Map(at => $".{Padded(at, numbers.DraftDigits)}").IfNone(""),
        };

    internal Option<(int Stage, int Ordinal, Option<int> Draft)> Parse(string text)
        => this switch {
            Lettered letters => text.Length >= 1 && text.Length <= letters.MaxLetters
                ? toSeq(text).Map(letter => Some(letters.Symbols.IndexOf(char.ToUpperInvariant(letter), StringComparison.Ordinal)).Filter(static at => at >= 0))
                    .Traverse(static digit => digit).As()
                    .Map(digits => (0, digits.Fold(0, (total, digit) => total * letters.Symbols.Length + digit + 1), Option<int>.None))
                : None,
            Numbered numbers => text.Split('.') switch {
                [var issue] => Issue(numbers, issue).Map(static held => (held.Stage, held.Ordinal, Option<int>.None)),
                [var issue, var draft] when draft.Length == numbers.DraftDigits =>
                    from held in Issue(numbers, issue)
                    from at in Whole(draft)
                    select (held.Stage, held.Ordinal, Some(at)),
                _ => None,
            },
        };

    private static Option<(int Stage, int Ordinal)> Issue(Numbered numbers, string text)
        => numbers.Stages.Map(static (stage, index) => (Stage: stage, Index: index))
            .Filter(row => text.StartsWith(row.Stage, StringComparison.OrdinalIgnoreCase) && text.Length - row.Stage.Length is var digits
                && digits >= numbers.MinDigits && digits <= numbers.MaxDigits)
            .Choose(row => Whole(text[row.Stage.Length..]).Map(ordinal => (row.Index, ordinal))).Head;

    private static Option<int> Whole(string text) => int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out int value) ? value : None;

    private static string Padded(int value, int digits) => value.ToString(CultureInfo.InvariantCulture).PadLeft(digits, '0');

    private static int PowerOfTen(int digits) => Enumerable.Repeat(10, digits).Aggregate(1, static (product, ten) => product * ten);

    private static Seq<char> Digits(string symbols, int remaining)
        => remaining <= 0 ? [] : symbols[(remaining - 1) % symbols.Length].Cons(Digits(symbols, (remaining - 1) / symbols.Length));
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
            Fault.Unless(stage >= 0 && stage < scheme.StageCount, DraftingReason.Range, stage),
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

public sealed record Revision(RevisionIndex Index, LocalDate Date, string Description, Option<string> Approval = default, Option<string> Zone = default);

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class RevisionColumn {
    public static readonly RevisionColumn Zone = new(LabelAnchor.Center, static revision => revision.Zone);
    public static readonly RevisionColumn Index = new(LabelAnchor.Center, static revision => revision.Index.ToString());
    public static readonly RevisionColumn Description = new(LabelAnchor.Left, static revision => revision.Description);
    public static readonly RevisionColumn Date = new(LabelAnchor.Center, static revision => LocalDatePattern.Iso.Format(revision.Date));
    public static readonly RevisionColumn Approval = new(LabelAnchor.Center, static revision => revision.Approval);

    public LabelAnchor Anchor { get; }

    [UseDelegateFromConstructor]
    public partial Option<string> Text(Revision revision);
}

public sealed record RevisionTableForm {
    private RevisionTableForm(string title, UnitsNet.Length rowHeight, Seq<(RevisionColumn Column, string Heading, UnitsNet.Length Width)> columns)
        => (Title, RowHeight, Columns) = (title, rowHeight, columns);

    public string Title { get; }
    public UnitsNet.Length RowHeight { get; }
    public Seq<(RevisionColumn Column, string Heading, UnitsNet.Length Width)> Columns { get; }
    public UnitsNet.Length Width => Columns.Fold(UnitsNet.Length.Zero, static (total, column) => total + column.Width);
    public Option<Clause> Source { get; private init; }

    public static Fin<RevisionTableForm> AsmeY14(UnitsNet.Length description, bool zoned = true)
        => Validated("REVISION HISTORY", UnitsNet.Length.FromInches(0.25m), [
            .. zoned ? Seq((RevisionColumn.Zone, "ZONE", UnitsNet.Length.FromInches(0.6m))) : [],
            (RevisionColumn.Index, "REV", UnitsNet.Length.FromInches(0.4m)),
            (RevisionColumn.Description, "DESCRIPTION", description),
            (RevisionColumn.Date, "DATE", UnitsNet.Length.FromInches(1.2m)),
            (RevisionColumn.Approval, "APPROVED", UnitsNet.Length.FromInches(1.2m)),
        ]).Map(static form => form with { Source = Publication.AsmeY14Part1.At("Fig. 7-1") });

    [MethodShape]
    public static Fin<RevisionTableForm> Validated(string title, UnitsNet.Length rowHeight, Seq<(RevisionColumn Column, string Heading, UnitsNet.Length Width)> columns)
        => (Fault.Unless(SheetBounds.Positive(rowHeight), DraftingReason.Range, rowHeight),
            Fault.Unless(!columns.IsEmpty, DraftingReason.Empty, nameof(Columns)),
            columns.Map(static (column, index) => Fault.Unless(SheetBounds.Positive(column.Width), DraftingReason.Range, column.Width, index)).Traverse(static held => held).As())
            .Apply((_, _, _) => new RevisionTableForm(title, rowHeight, columns.Strict())).As();

    // --- [MARKS]

    internal SheetMarks Marks(Seq<Revision> revisions, StyleMetrics style) {
        SheetBounds Cell(UnitsNet.Length left, UnitsNet.Length width, int row) => new(left, RowHeight * -(row + 1), left + width, RowHeight * -row);
        UnitsNet.Length height = UnitMath.Min(style.Height, RowHeight / 2);
        Seq<UnitsNet.Length> lefts = Columns.Scan(UnitsNet.Length.Zero, static (at, column) => at + column.Width).Strict();
        Seq<(SheetBounds Area, string Text, LabelAnchor Anchor)> cells =
            (Area: Cell(UnitsNet.Length.Zero, Width, 0), Text: Title, Anchor: LabelAnchor.Center)
                .Cons(Columns.Map((column, index) => (Area: Cell(lefts[index], column.Width, 1), Text: column.Heading, Anchor: LabelAnchor.Center)))
            + revisions.Map((revision, row) => Columns.Map((column, index) => (
                Area: Cell(lefts[index], column.Width, row + 2), Text: column.Column.Text(revision).IfNone(""), column.Column.Anchor))).Flatten();
        return new(
            cells.Map(cell => (style.Lines.Narrow, cell.Area.Outline)),
            cells.Filter(static cell => cell.Text.Length > 0).Map(cell => (
                cell.Text, (cell.Anchor is LabelAnchor.Left ? cell.Area.Left + style.LineThickness * 4 : cell.Area.Center.X, cell.Area.Center.Y), height, cell.Anchor)));
    }
}
