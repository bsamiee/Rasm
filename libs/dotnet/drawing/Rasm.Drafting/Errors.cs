using Rasm.Drafting.Designations;
using Rasm.Drafting.Issues;
using Rasm.Drafting.Sheets;
using Rasm.Drafting.Annotation;
using System.Globalization;
using UnitsNet;

namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DraftingReason(string Message, Option<Error> Inner = default) : Expected(Message, 0, Inner), IValidationError<DraftingReason> {

    // --- [CATALOGS]

    public sealed record Unknown(string Description) : DraftingReason(Description);

    public sealed record Blank(string Name) : DraftingReason("A name cannot be blank");

    public sealed record NoEntries(string Catalog) : DraftingReason($"{Catalog} has no entries");

    public sealed record Repeated(Seq<string> Names) : DraftingReason($"Duplicate entries in {string.Join(", ", Names)}");

    public static DraftingReason Create(string message) => new Unknown(message);

    // --- [SCALES]

    public sealed record ScaleRatio(QuantityValue Ratio)
        : DraftingReason(string.Create(CultureInfo.InvariantCulture, $"Scale {Ratio} must be finite and positive"));

    public sealed record ScaleTerms(string Text, Option<int> Index = default)
        : DraftingReason($"Expected two positive whole numbers in {Text}");

    public sealed record ScaleLengths(UnitsNet.Length Paper, UnitsNet.Length Model)
        : DraftingReason("Paper and model lengths must be finite and positive");

    // --- [ANNOTATION]

    public sealed record LetteringHeight(UnitsNet.Length Height) : DraftingReason("Lettering height must be finite and positive");

    public sealed record DimensionLengths(DimensionMetrics Dimensions) : DraftingReason("Dimension style lengths must be finite and nonnegative");

    // --- [SHEETS]

    public sealed record Margins(
        UnitsNet.Length Binding, UnitsNet.Length Border, Option<UnitsNet.Length> Limit, Option<(UnitsNet.Length Reach, UnitsNet.Length TitleBlock)> Centering)
        : DraftingReason("Margins, zone limit and centring dimensions must be finite and nonnegative");

    public sealed record Extent(UnitsNet.Length Width, UnitsNet.Length Height, DraftingConvention Convention)
        : DraftingReason("Sheet dimensions must be finite and leave a drawing field in both orientations");

    public sealed record ZoneAlphabet(string Symbols) : DraftingReason("Sheet zone rows require letters");

    public sealed record PixelDensity(double Density, UnitsNet.Length Width, UnitsNet.Length Height)
        : DraftingReason(string.Create(CultureInfo.InvariantCulture, $"Cannot rasterize {Width} by {Height} at {Density} DPI"));

    // --- [DESIGNATIONS]

    public sealed record InvalidField(NameField Definition, int Index)
        : DraftingReason(string.Create(CultureInfo.InvariantCulture, $"Invalid field {Definition.Key} at index {Index}"));

    public sealed record NameBroken(NamingStandard Standard, string Text) : DraftingReason($"{Text} does not conform to {Standard.Name}");

    public sealed record Ambiguous(NamingStandard Standard, HashMap<NameField, string> Fields)
        : DraftingReason($"The supplied fields cannot be recovered from the {Standard.Name} name");

    public sealed record NumberTaken(StandardName Number, int Index)
        : DraftingReason(string.Create(CultureInfo.InvariantCulture, $"Duplicate sheet number {Number} at index {Index}"));

    // --- [TITLE_BLOCKS]

    public sealed record RevisionLetters(RevisionAlphabet Alphabet, string Letters) : DraftingReason($"Invalid revision letters {Letters}");

    public sealed record RevisionOrdinal(RevisionAlphabet Alphabet, int Ordinal)
        : DraftingReason(string.Create(CultureInfo.InvariantCulture, $"Revision {Ordinal} lies outside the alphabet"));

    public sealed record IssueDate(string Text) : DraftingReason($"{Text} is not an ISO 8601 date");

    public sealed record TitleMissing(TitleField Field) : DraftingReason($"Missing title block field {Field.Name}");

    public sealed record TitleInvalid(TitleField Field, Option<Error> Inner) : DraftingReason($"Invalid title block field {Field.Name}", Inner);

    public sealed record TitleUnknown(Seq<TitleField> Fields)
        : DraftingReason($"Undeclared title block fields {string.Join(", ", Fields.Map(static field => field.Name))}");
}
