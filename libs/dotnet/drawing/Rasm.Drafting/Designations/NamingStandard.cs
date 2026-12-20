using System.Buffers;
using System.Diagnostics.CodeAnalysis;

namespace Rasm.Drafting.Designations;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NamingStandard {

    // --- [FIELDS]

    private NamingStandard(string name, NameLayout layout, Seq<NameField> fields) {
        (Name, Layout, Fields) = (name, layout, fields.Strict());
        _allowed = [.. Fields.Select(static field => SearchValues.Create(field.Characters))];
        SequenceAt = Fields.TakeWhile(static field => field.Role is not FieldRole.Sequence).Count();
        UnambiguousSequencePrefix = Fields.Take(SequenceAt).ForAll(static field => field.Required);
        DesignatorAt = Fields.Choose(static (index, field) => field.Role is FieldRole.Designator ? Some(index) : None).Head;
        _fieldIndices = Fields.Index().ToFrozenDictionary(static row => row.Item.Key, static row => row.Index, StringComparer.Ordinal);
        _hashCode = HashCode.Combine(name, layout, Fields);
    }

    public string Name { get; }
    public NameLayout Layout { get; }
    public Seq<NameField> Fields { get; }
    private readonly ImmutableArray<SearchValues<char>> _allowed;
    internal int SequenceAt { get; }
    internal bool UnambiguousSequencePrefix { get; }
    internal Option<int> DesignatorAt { get; }
    private readonly FrozenDictionary<string, int> _fieldIndices;
    private readonly int _hashCode;

    internal Option<int> Rank(int index, ReadOnlySpan<char> value) => Fields[index].Rank(value, _allowed[index]);

    public Option<NameField> Field(string key) => FieldIndex(key).Map(index => Fields[index]);
    internal Option<int> FieldIndex(string key) => _fieldIndices.TryGetValue(key, out int index) ? Some(index) : None;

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
    private static readonly NameField s_discipline = new("discipline", Upper, MaxWidth: 2, Role: FieldRole.Designator);

    // --- [SHEETS]

    public static readonly NamingStandard Uds = new("UDS", new NameLayout.Positional('-', '-'), [
        s_discipline,
        new("sheet-type", Digit, MaxWidth: 1),
        new("sequence", Digit, MinWidth: 2, MaxWidth: 2, Role: FieldRole.Sequence) { FirstNumber = 1 },
        new("suffix", UpperDigit, MaxWidth: 3, Required: false),
    ]);

    public static readonly NamingStandard Iso19650 = new("ISO 19650", new NameLayout.Delimited('-'), [
        .. Seq("project", "originator", "functional", "spatial", "form", "discipline").Map(static key => new NameField(key, UpperDigit)),
        new("number", Digit, MaxWidth: 9, Role: FieldRole.Sequence),
    ]);

    // --- [LAYERS]

    public static readonly NamingStandard Ncs = new("NCS", new NameLayout.Delimited('-'), [
        s_discipline,
        new("major-group", UpperDigit + "~", MinWidth: 4, MaxWidth: 4),
        new("minor-group", UpperDigit + "~", MinWidth: 4, MaxWidth: 4, Required: false),
        new("second-minor-group", UpperDigit + "~", MinWidth: 4, MaxWidth: 4, Required: false),
        new("status", "ADEFMNTX123456789", MaxWidth: 1, Required: false),
    ]);

    public static readonly NamingStandard Iso13567 = new("ISO 13567", new NameLayout.Positional('-'), [
        .. Seq(("agent", 2), ("element", 6), ("presentation", 2)).Map(static slot => new NameField(slot.Item1, UpperDigit + "_", MaxWidth: slot.Item2)),
        .. Seq(("status", 1), ("sector", 4), ("phase", 1), ("projection", 1), ("scale", 1), ("work-package", 2))
            .Map(static slot => new NameField(slot.Item1, UpperDigit + "_", MaxWidth: slot.Item2, Required: false)),
        new("user-defined", LetterDigit + "_", Required: false),
    ]);

    public static readonly NamingStandard AecUk = new("AEC (UK)", new NameLayout.Delimited('-'), [
        new("role", UpperDigit, MaxWidth: 2),
        new("classification", LetterDigit + "_", MinWidth: 5),
        new("presentation", "DHMPTX", MaxWidth: 1),
        new("description", LetterDigit),
        new("view", Letter, MinWidth: 3, MaxWidth: 3, Required: false),
    ]);

    // --- [STANDARDS]

    [MethodShape]
    public static Fin<NamingStandard> Validated(string name, NameLayout layout, Seq<NameField> fields) {
        Seq<string> duplicateKeys = toSeq(fields.GroupBy(static field => field.Key, StringComparer.Ordinal)
            .Where(static group => group.Skip(1).Any())
            .Select(static group => group.Key)).Strict();
        Seq<string> sequences = fields.Filter(static field => field.Role is FieldRole.Sequence).Map(static field => field.Key).Strict();
        Seq<string> repeated = (duplicateKeys + (sequences.Count > 1 ? sequences : [])).Distinct().Strict();
        return (guard<Error>(!string.IsNullOrWhiteSpace(name), () => new DraftingReason.Blank(name)).ToFin(),
                guard<Error>(!fields.IsEmpty, () => new DraftingReason.NoEntries(name)).ToFin(),
                guard<Error>(repeated.IsEmpty, () => new DraftingReason.Repeated(repeated)).ToFin(),
                fields.Map((field, index) => guard<Error>(
                    field.MinWidth >= 1 && field.MaxWidth.ForAll(max => max >= field.MinWidth)
                    && !string.IsNullOrEmpty(field.Characters)
                    && (field.Role, field.FirstNumber) is (FieldRole.Sequence, >= 0) or (FieldRole.Code or FieldRole.Designator, 0)
                    && !string.IsNullOrWhiteSpace(field.Key)
                    && (layout is NameLayout.Delimited || field.MaxWidth.IsSome || index == fields.Count - 1),
                    () => new DraftingReason.InvalidField(field, index)).ToFin()).Traverse(static held => held).As())
            .Apply((_, _, _, _) => new NamingStandard(name.Trim(), layout, fields)).As();
    }

    internal int CompareTo(NamingStandard other)
        => ReferenceEquals(this, other) ? 0
        : string.CompareOrdinal(Name, other.Name) is var name and not 0 ? name
        : (Layout.Order, Fields.Count).CompareTo((other.Layout.Order, other.Fields.Count)) is var shape and not 0 ? shape
        : Fields.Zip(other.Fields, static (left, right) => left.CompareTo(right)).FirstOrDefault(static order => order is not 0);
}
