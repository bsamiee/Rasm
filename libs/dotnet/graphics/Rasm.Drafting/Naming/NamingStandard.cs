using System.Buffers;
using System.Diagnostics.CodeAnalysis;

namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NamingStandard {
    private readonly ImmutableArray<SearchValues<char>> _allowed;
    private readonly int _hashCode;
    private readonly Lazy<string> _order;

    public string Name { get; }
    public NameLayout Layout { get; }
    public Seq<NameField> Fields { get; }
    public Option<Clause> Source { get; private init; }
    internal HashMap<string, int> Indices { get; }
    internal Seq<int> Starts { get; }
    internal int SequenceAt { get; }
    internal bool UnambiguousSequencePrefix { get; }

    private NamingStandard(string name, NameLayout layout, Seq<NameField> fields) {
        (Name, Layout, Fields) = (name, layout, fields.Strict());
        _allowed = [.. Fields.Select(static field => SearchValues.Create(field.Characters))];
        Starts = layout is NameLayout.Positional
            ? Fields.Scan(0L, static (start, field) => start + field.MaxWidth.IfNone(0)).Take(Fields.Count).Map(static start => int.CreateSaturating(start)).Strict() : [];
        SequenceAt = Fields.TakeWhile(static field => field.FirstNumber.IsNone).Count();
        UnambiguousSequencePrefix = Fields.Take(SequenceAt).ForAll(static field => field.Required);
        Indices = toHashMap(Fields.Map(static (field, index) => (field.Key, index)));
        _hashCode = HashCode.Combine(name, layout, Fields);
        _order = new(() => (Name, Layout, Fields).ToString());
    }

    [MethodShape]
    public static Fin<NamingStandard> Validated(string name, NameLayout layout, Seq<NameField> fields) {
        Seq<string> sequences = fields.Filter(static field => field.FirstNumber.IsSome).Map(static field => field.Key).Strict();
        Seq<string> repeated = (toSeq(fields.CountBy(static field => field.Key, StringComparer.Ordinal).Where(static held => held.Value > 1).Select(static held => held.Key))
            + (sequences.Count > 1 ? sequences : [])).Distinct().Strict();
        return (Fault.Unless(!string.IsNullOrWhiteSpace(name), DraftingReason.Blank, nameof(Name)),
                Fault.Unless(!fields.IsEmpty, DraftingReason.Empty, nameof(Fields)),
                Fault.Unless(repeated.IsEmpty, DraftingReason.Repeated, string.Join(", ", repeated)),
                fields.Map((field, index) => Fault.Unless(
                    field.MinWidth >= 1 && field.MaxWidth.ForAll(max => max >= field.MinWidth)
                    && !string.IsNullOrEmpty(field.Characters)
                    && field.FirstNumber.ForAll(first => first >= 0 && field.Codes.IsEmpty) && field.Codes.ForAll(static row => row.Code.Length > 0)
                    && !string.IsNullOrWhiteSpace(field.Key)
                    && (layout is NameLayout.Delimited || field.MaxWidth.IsSome || index == fields.Count - 1),
                    DraftingReason.Range, field.Key, index)).Traverse(identity).As())
            .Apply((_, _, _, _) => new NamingStandard(name.Trim(), layout, fields)).As();
    }

    public Option<NameField> Field(string key) => Indices.Find(key).Map(index => Fields[index]);

    public Seq<NameRefusal> Check(string text)
        => Layout.Parse(this, text).IsSome ? [] : Layout.Refusals(this, text).Strict();

    internal (Option<int> Rank, Option<DraftingReason> Refusal) Classify(int index, ReadOnlySpan<char> value) => Fields[index].Classify(value, _allowed[index]);

    internal int CompareTo(NamingStandard other)
        => ReferenceEquals(this, other) ? 0 : string.CompareOrdinal(_order.Value, other._order.Value);

    public bool Equals([NotNullWhen(true)] NamingStandard? other)
        => other is not null && (ReferenceEquals(this, other)
            || (_hashCode == other._hashCode && string.Equals(Name, other.Name, StringComparison.Ordinal) && Layout.Equals(other.Layout)
                && Fields == other.Fields));

    public override int GetHashCode() => _hashCode;

    private const string Upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    private const string Letter = Upper + "abcdefghijklmnopqrstuvwxyz";
    private const string Digit = "0123456789";
    private const string UpperDigit = Upper + Digit;
    private const string LetterDigit = Letter + Digit;

    // --- [CODES]

    public static Seq<(string Code, string Meaning)> Disciplines { get; } = [
        ("G", "General"), ("H", "Hazardous Materials"), ("V", "Survey/Mapping"), ("B", "Geotechnical"), ("C", "Civil"), ("L", "Landscape"), ("S", "Structural"),
        ("A", "Architectural"), ("I", "Interiors"), ("Q", "Equipment"), ("F", "Fire Protection"), ("P", "Plumbing"), ("D", "Process"), ("M", "Mechanical"),
        ("E", "Electrical"), ("W", "Distributed Energy"), ("T", "Telecommunications"), ("R", "Resource"), ("X", "Other Disciplines"),
        ("Z", "Contractor/Shop Drawings"), ("O", "Operations"),
    ];

    public static Seq<(string Code, string Meaning)> SheetTypes { get; } = [
        ("0", "General"), ("1", "Plans"), ("2", "Elevations"), ("3", "Sections"), ("4", "Large-Scale Views"), ("5", "Details"),
        ("6", "Schedules and Diagrams"), ("7", "User Defined"), ("8", "User Defined"), ("9", "3D Representations"),
    ];

    private static readonly NameField s_discipline = new("discipline", Upper, MaxWidth: 2) {
        Codes = Disciplines, Source = Publication.Ncs.At("UDS 1.3, Level 1 Discipline Designators"),
    };

    // --- [SHEETS]

    public static readonly NamingStandard Uds = new("UDS", new NameLayout.Positional('-', '-'), [
        s_discipline,
        new("sheet-type", Digit, MaxWidth: 1) { Codes = SheetTypes, Source = Publication.Ncs.At("UDS 1.3, Sheet Type Designators") },
        new("sequence", Digit, MinWidth: 2, MaxWidth: 2) { FirstNumber = 1 },
        new("suffix", UpperDigit, MaxWidth: 3, Required: false),
    ]) { Source = Publication.Ncs.At("UDS 1.3, Standard Sheet Identification") };

    public static readonly NamingStandard Iso19650 = new("ISO 19650", new NameLayout.Delimited('-'), [
        .. Seq("project", "originator", "functional", "spatial", "form", "discipline").Map(static key => new NameField(key, UpperDigit)),
        new("number", Digit, MaxWidth: 9) { FirstNumber = 0 },
    ]) { Source = Publication.BsEnIso19650Part2.At("UK National Annex") };

    // --- [LAYERS]

    public static readonly NamingStandard Ncs = new("NCS", new NameLayout.Delimited('-'), [
        s_discipline,
        new("major-group", UpperDigit + "~", MinWidth: 4, MaxWidth: 4),
        new("minor-group", UpperDigit + "~", MinWidth: 4, MaxWidth: 4, Required: false),
        new("second-minor-group", UpperDigit + "~", MinWidth: 4, MaxWidth: 4, Required: false),
        new("status", "ADEFMNTX123456789", MaxWidth: 1, Required: false),
    ]) { Source = Publication.Ncs.At("CAD Layer Guidelines") };

    public static readonly NamingStandard Iso13567 = new("ISO 13567", new NameLayout.Positional('-'), [
        .. Seq(("agent", 2), ("element", 6), ("presentation", 2)).Map(static slot => new NameField(slot.Item1, UpperDigit + "_", MaxWidth: slot.Item2)),
        .. Seq(("status", 1), ("sector", 4), ("phase", 1), ("projection", 1), ("scale", 1), ("work-package", 2))
            .Map(static slot => new NameField(slot.Item1, UpperDigit + "_", MaxWidth: slot.Item2, Required: false)),
        new("user-defined", LetterDigit + "_", Required: false),
    ]) { Source = Publication.Iso13567.At("6 and 7") };

    public static readonly NamingStandard AecUk = new("AEC (UK)", new NameLayout.Delimited('-'), [
        new("role", UpperDigit, MaxWidth: 2),
        new("classification", LetterDigit + "_", MinWidth: 5),
        new("presentation", "DHMPTX", MaxWidth: 1),
        new("description", LetterDigit),
        new("view", Letter, MinWidth: 3, MaxWidth: 3, Required: false),
    ]) { Source = Publication.AecUkLayers.At("The Layer Naming Standard") };

    // --- [CATALOGS]

    public static Seq<NamingStandard> Sheets { get; } = [Uds, Iso19650];
    public static Seq<NamingStandard> Layers { get; } = [Ncs, Iso13567, AecUk];
}
