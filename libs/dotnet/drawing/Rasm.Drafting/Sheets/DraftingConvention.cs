using Rasm.Drafting.Issues;
using Rasm.Drafting.Annotation;
using System.ComponentModel;
using UnitsNet;
using UnitsNet.Units;

namespace Rasm.Drafting.Sheets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DraftingConvention {

    // --- [CONVENTIONS]

    private DraftingConvention(
        UnitsNet.Length binding, UnitsNet.Length border, ListSortDirection rowOrder, ListSortDirection columnOrder,
        LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions, string zoneLetters,
        Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions,
        Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default,
        TextOrientation textOrientation = TextOrientation.Aligned)
        => (Binding, Border, RowOrder, ColumnOrder, TopRightZonesUpTo, Centering, Lettering, Terminator, Revisions, TextOrientation, ZoneLetters, Divisions) =
            (binding, border, rowOrder, columnOrder, topRightZonesUpTo, centering, lettering, terminator, revisions, textOrientation, zoneLetters, divisions);

    public UnitsNet.Length Binding { get; }
    public UnitsNet.Length Border { get; }
    public LengthUnit Unit => Binding.Unit;
    public bool IsMetric
        => Unit is LengthUnit.Millimeter or LengthUnit.Centimeter or LengthUnit.Decimeter or LengthUnit.Meter
            or LengthUnit.Kilometer or LengthUnit.Micrometer or LengthUnit.Nanometer;
    public ListSortDirection RowOrder { get; }
    public ListSortDirection ColumnOrder { get; }
    public Option<UnitsNet.Length> TopRightZonesUpTo { get; }
    public Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> Centering { get; }
    public LetteringStandard Lettering { get; }
    public Terminator Terminator { get; }
    public RevisionAlphabet Revisions { get; }
    public TextOrientation TextOrientation { get; }
    public string ZoneLetters { get; }
    public Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> Divisions { get; }

    // --- [ZONING]

    public static readonly DraftingConvention Iso = new(
        UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.FromMillimeters(10), ListSortDirection.Descending, ListSortDirection.Ascending,
        LetteringStandard.Iso3098, Terminator.ClosedArrow, RevisionAlphabet.Iso, RevisionAlphabet.Iso.Symbols,
        static (side, _, _) => {
            UnitsNet.Length pitch = UnitsNet.Length.FromMillimeters(50);
            int half = (int)QuantityValue.Round(side / (pitch * 2), MidpointRounding.ToEven);
            return Stepped(side / 2, pitch, 1 - half, half - 1);
        },
        topRightZonesUpTo: UnitsNet.Length.FromMillimeters(210), centering: (Reach: UnitsNet.Length.FromMillimeters(10), TitleBlock: UnitsNet.Length.FromMillimeters(180)),
        textOrientation: TextOrientation.Aligned);
    public static readonly DraftingConvention Asme = new(
        UnitsNet.Length.FromInches(0.5m), UnitsNet.Length.FromInches(0.5m), ListSortDirection.Ascending, ListSortDirection.Descending,
        LetteringStandard.AsmeY142, Terminator.ClosedArrow, RevisionAlphabet.Asme, RevisionAlphabet.Iso.Symbols,
        static (side, _, _) => side > UnitsNet.Length.Zero
            && 2 * (int)QuantityValue.Round(side / UnitsNet.Length.FromInches(11), MidpointRounding.ToPositiveInfinity) is > 1 and var count
                ? Stepped(UnitsNet.Length.Zero, side / count, 1, count - 1)
                : [],
        textOrientation: TextOrientation.Unidirectional);
    public static readonly DraftingConvention Ncs = new(
        UnitsNet.Length.FromInches(1.5m), UnitsNet.Length.FromInches(0.75m), ListSortDirection.Ascending, ListSortDirection.Ascending,
        LetteringStandard.AsmeY142, Terminator.Oblique, RevisionAlphabet.Asme, RevisionAlphabet.Iso.Symbols,
        static (_, first, last) => {
            UnitsNet.Length pitch = UnitsNet.Length.FromInches(1.5m);
            return Stepped(first, pitch, 1, (int)QuantityValue.Round((last - first) / pitch, MidpointRounding.ToPositiveInfinity) - 1);
        },
        textOrientation: TextOrientation.Aligned);

    [MethodShape]
    public static Fin<DraftingConvention> Validated(
        UnitsNet.Length binding, UnitsNet.Length border, ListSortDirection rowOrder, ListSortDirection columnOrder,
        LetteringStandard lettering, Terminator terminator, RevisionAlphabet revisions, string zoneLetters,
        Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, Seq<UnitsNet.Length>> divisions,
        Option<UnitsNet.Length> topRightZonesUpTo = default, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> centering = default,
        TextOrientation textOrientation = TextOrientation.Aligned) {
        Seq<string> duplicates = toSeq(zoneLetters.GroupBy(char.ToUpperInvariant).Where(static group => group.Skip(1).Any()).Select(static group => group.Key.ToString())).Strict();
        return (guard<Error>(
                    Measured(binding) && Measured(border) && topRightZonesUpTo.ForAll(Measured)
                        && centering.ForAll(static held => Measured(held.Reach) && Measured(held.TitleBlock)),
                    () => new DraftingReason.Margins(binding, border, topRightZonesUpTo, centering)).ToFin(),
                guard<Error>(Enum.IsDefined(rowOrder) && Enum.IsDefined(columnOrder) && Enum.IsDefined(textOrientation),
                    () => new DraftingReason.Unknown($"Invalid convention enum value ({rowOrder}, {columnOrder}, {textOrientation})")).ToFin(),
                guard<Error>(zoneLetters.Length > 0, static () => new DraftingReason.NoEntries(nameof(ZoneLetters))).ToFin(),
                guard<Error>(zoneLetters.All(char.IsLetter), () => new DraftingReason.ZoneAlphabet(zoneLetters)).ToFin(),
                guard<Error>(duplicates.IsEmpty, () => new DraftingReason.Repeated(duplicates)).ToFin())
            .Apply((_, _, _, _, _) => new DraftingConvention(
                binding, border, rowOrder, columnOrder, lettering, terminator, revisions, zoneLetters, divisions, topRightZonesUpTo, centering, textOrientation)).As();
    }

    private static Seq<UnitsNet.Length> Stepped(UnitsNet.Length origin, UnitsNet.Length pitch, int first, int last)
        => last >= first ? toSeq(Range(first, last - first + 1)).Map(step => origin + pitch * step) : [];

    internal static bool Measured(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && !QuantityValue.IsNegative(length.Value);
    internal static bool Positive(UnitsNet.Length length) => QuantityValue.IsFinite(length.Value) && length > UnitsNet.Length.Zero;
}
