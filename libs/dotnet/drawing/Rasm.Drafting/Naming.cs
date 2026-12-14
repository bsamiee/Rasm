using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;

namespace Rasm.Drafting;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None, EqualityComparisonOperators = OperatorsGeneration.None, ComparisonOperators = OperatorsGeneration.None, SkipIComparable = true)]
[ValidationError<Fault<DraftingReason>>]
public sealed partial class Discipline {
    public static readonly Discipline General = new("G");
    public static readonly Discipline HazardousMaterials = new("H");
    public static readonly Discipline Survey = new("V");
    public static readonly Discipline Geotechnical = new("B");
    public static readonly Discipline Civil = new("C");
    public static readonly Discipline Landscape = new("L");
    public static readonly Discipline Structural = new("S");
    public static readonly Discipline Architectural = new("A");
    public static readonly Discipline Interiors = new("I");
    public static readonly Discipline Equipment = new("Q");
    public static readonly Discipline FireProtection = new("F");
    public static readonly Discipline Plumbing = new("P");
    public static readonly Discipline Process = new("D");
    public static readonly Discipline Mechanical = new("M");
    public static readonly Discipline Electrical = new("E");
    public static readonly Discipline DistributedEnergy = new("W");
    public static readonly Discipline Telecommunications = new("T");
    public static readonly Discipline Resource = new("R");
    public static readonly Discipline OtherDisciplines = new("X");
    public static readonly Discipline Contractor = new("Z");
    public static readonly Discipline Operations = new("O");
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class FieldRole {
    private static readonly string s_designators = string.Concat(Discipline.Items.Select(static item => item.Key));

    public static readonly FieldRole Code = new(static _ => Some(0));
    public static readonly FieldRole Designator = new(static designator => designator is [var letter, ..] && s_designators.IndexOf(letter, StringComparison.Ordinal) is >= 0 and var rank ? Some(rank) : None);
    public static readonly FieldRole Sequence = new(static value => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int sequence) ? Some(sequence) : None);

    [UseDelegateFromConstructor]
    public partial Option<int> Rank(ReadOnlySpan<char> value);

    public int Compare(ReadOnlySpan<char> left, ReadOnlySpan<char> right) => Rank(left).CompareTo(Rank(right)) is var order and not 0 ? order : left.SequenceCompareTo(right);
}

[RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record NameLayout {
    internal abstract (int Kind, char Symbol) OrderKey { get; }
    internal abstract string Compose(Seq<NameField> fields, HashMap<NameField, string> entries);
    internal abstract Option<ImmutableArray<System.Range>> Split(NamingStandard standard, string text);

    internal static int LastPresent(ReadOnlySpan<System.Range> values) => values.LastIndexOfAnyExcept(default(System.Range));

    public sealed record Delimited(char Separator) : NameLayout {
        internal override (int Kind, char Symbol) OrderKey => (0, Separator);
        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries)
            => string.Join(Separator, fields.Map(entries.Find).Somes());
        internal override Option<ImmutableArray<System.Range>> Split(NamingStandard standard, string text)
            => standard.Fields.Fold(
                    (Start: 0, Values: ImmutableArray<System.Range>.Empty),
                    (state, field) => state.Start <= text.Length && TokenEnd(text, state.Start) is var end && field.Fits(end - state.Start)
                        ? (end + 1, state.Values.Add(state.Start..end))
                        : (state.Start, state.Values.Add(default))) switch {
                            var (start, values) when start > text.Length => Some(values),
                            _ => None,
                        };

        private int TokenEnd(string text, int start) => text.IndexOf(Separator, start) is >= 0 and var end ? end : text.Length;
    }

    public sealed record Positional(char Pad) : NameLayout {
        internal override (int Kind, char Symbol) OrderKey => (1, Pad);
        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries)
            => string.Concat(fields
                .Map((field, index) => (Entry: entries.Find(field), Width: index == fields.Count - 1 ? 0 : field.MaxWidth.IfNone(0)))
                .AsEnumerable().Reverse().SkipWhile(static slot => slot.Entry.IsNone).Reverse()
                .Select(slot => slot.Entry.Match(Some: entry => entry.PadRight(slot.Width, Pad), None: () => new string(Pad, slot.Width))));
        internal override Option<ImmutableArray<System.Range>> Split(NamingStandard standard, string text) {
            ImmutableArray<System.Range> values = [.. standard.Ends.Select((end, at) => Value(text, at is 0 ? 0 : standard.Ends[at - 1], end))];
            return LastPresent(values.AsSpan()) switch {
                < 0 => text.Length is 0,
                var last when standard.Ends[last] is int.MaxValue => values[last].End.Value == text.Length,
                var last => standard.Ends[last] == text.Length,
            } ? Some(values) : None;
        }

        private System.Range Value(string text, int start, int end)
            => text.AsSpan(int.Min(start, text.Length)..int.Min(end, text.Length)).TrimEnd(Pad).Length is > 0 and var length ? start..(start + length) : default;
    }
}

public sealed record NamingStandard {
    private NamingStandard(string name, NameLayout layout, Seq<NameField> fields) {
        (Name, Layout, Fields) = (name, layout, fields);
        SequenceAt = fields.TakeWhile(static field => field.Role != FieldRole.Sequence).Count();
        Ends = [.. fields.Init.Scan(0, static (start, field) => int.CreateSaturating((long)start + field.MaxWidth.IfNone(int.MaxValue))).Tail, int.MaxValue];
    }

    public string Name { get; }
    public NameLayout Layout { get; }
    public Seq<NameField> Fields { get; }
    internal int SequenceAt { get; }
    internal ImmutableArray<int> Ends { get; }

    public bool Equals([NotNullWhen(true)] NamingStandard? other) => ReferenceEquals(this, other) || (other is not null && (Name, Layout, Fields).Equals((other.Name, other.Layout, other.Fields)));
    public override int GetHashCode() => Name.GetHashCode(StringComparison.Ordinal);

    private const string Upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    private const string Lower = "abcdefghijklmnopqrstuvwxyz";
    private const string Digit = "0123456789";
    private const string UpperDigit = Upper + Digit;
    private const string UpperDigitTilde = UpperDigit + "~";
    private const string UpperDigitUnderscore = UpperDigit + "_";
    private const string LetterDigitUnderscore = Upper + Lower + Digit + "_";

    public static readonly NamingStandard Uds = new("UDS", new NameLayout.Positional('-'), [
        new("discipline", FieldRole.Designator, MinWidth: 1, MaxWidth: 2, Required: true, Upper),
        new("sheet-type", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: true, Digit),
        new("sequence", FieldRole.Sequence, MinWidth: 2, MaxWidth: 2, Required: true, Digit),
        new("suffix-dash", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: false, ""),
        new("suffix", FieldRole.Code, MinWidth: 1, MaxWidth: 3, Required: false, UpperDigit),
    ]);
    public static readonly NamingStandard Iso19650 = new("ISO 19650", new NameLayout.Delimited('-'), [
        new("project", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: true, UpperDigit),
        new("originator", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: true, UpperDigit),
        new("functional", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: true, UpperDigit),
        new("spatial", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: true, UpperDigit),
        new("form", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: true, UpperDigit),
        new("discipline", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: true, UpperDigit),
        new("number", FieldRole.Sequence, MinWidth: 1, MaxWidth: 9, Required: true, Digit),
    ]);
    public static readonly NamingStandard Ncs = new("NCS", new NameLayout.Delimited('-'), [
        new("discipline", FieldRole.Designator, MinWidth: 1, MaxWidth: 2, Required: true, Upper),
        new("major-group", FieldRole.Code, MinWidth: 4, MaxWidth: 4, Required: true, UpperDigitTilde),
        new("minor-group", FieldRole.Code, MinWidth: 4, MaxWidth: 4, Required: false, UpperDigitTilde),
        new("second-minor-group", FieldRole.Code, MinWidth: 4, MaxWidth: 4, Required: false, UpperDigitTilde),
        new("status", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: false, "ADEFMNTX123456789"),
    ]);
    public static readonly NamingStandard Iso13567 = new("ISO 13567", new NameLayout.Positional('-'), [
        new("agent", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Required: true, UpperDigitUnderscore),
        new("element", FieldRole.Code, MinWidth: 1, MaxWidth: 6, Required: true, UpperDigitUnderscore),
        new("presentation", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Required: true, UpperDigitUnderscore),
        new("status", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: false, UpperDigitUnderscore),
        new("sector", FieldRole.Code, MinWidth: 1, MaxWidth: 4, Required: false, UpperDigitUnderscore),
        new("phase", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: false, UpperDigitUnderscore),
        new("projection", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: false, UpperDigitUnderscore),
        new("scale", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: false, UpperDigitUnderscore),
        new("work-package", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Required: false, UpperDigitUnderscore),
        new("user-defined", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: false, LetterDigitUnderscore),
    ]);
    public static readonly NamingStandard AecUk = new("AEC (UK)", new NameLayout.Delimited('-'), [
        new("role", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Required: true, UpperDigit),
        new("classification", FieldRole.Code, MinWidth: 5, MaxWidth: None, Required: true, LetterDigitUnderscore),
        new("presentation", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Required: true, "DHMPTX"),
        new("description", FieldRole.Code, MinWidth: 1, MaxWidth: None, Required: true, Upper + Lower + Digit),
        new("view", FieldRole.Code, MinWidth: 3, MaxWidth: 3, Required: false, Upper + Lower),
    ]);

    public static Fin<NamingStandard> Validated(string name, NameLayout layout, Seq<NameField> fields)
        => (Fault.Unless(!string.IsNullOrWhiteSpace(name), DraftingReason.Blank, name),
         Fault.Unless(!fields.IsEmpty && toHashSet(fields.Map(static field => field.Key)).Count == fields.Count && fields.Filter(static field => field.Role == FieldRole.Sequence).Count <= 1, DraftingReason.Repeated, fields.Map(static field => field.Key)),
         fields.Map(static (field, index) => Fault.Unless(field.MinWidth >= 1 && field.MaxWidth.ForAll(max => max >= field.MinWidth), DraftingReason.NameBroken, (field.MinWidth, field.MaxWidth), index)).Traverse(static held => held).As())
            .Apply((_, _, _) => new NamingStandard(name.Trim(), layout, fields)).As();
}

public sealed record NameField(string Key, FieldRole Role, int MinWidth, Option<int> MaxWidth, bool Required, string Characters) {
    public bool Fits(int length) => length >= MinWidth && MaxWidth.ForAll(max => length <= max);
    public bool Allows(ReadOnlySpan<char> value) => Fits(value.Length) && !value.ContainsAnyExcept(Characters) && Role.Rank(value).IsSome;
}

[ComplexValueObject(SkipFactoryMethods = true, SkipToString = true, DefaultStringComparison = StringComparison.Ordinal)]
public sealed partial class StandardName : IComparable<StandardName> {

    // --- [VALUES]

    private StandardName(NamingStandard standard, string text, ImmutableArray<System.Range> values) : this(standard, text) => _values = values;

    [IgnoreMember]
    private readonly ImmutableArray<System.Range> _values;

    public NamingStandard Standard { get; }
    public string Text { get; }

    public Seq<(NameField Field, string Value)> Fields
        => Standard.Fields.Map((nameField, at) => (Field: nameField, Value: Value(at).ToString())).Filter(static entry => entry.Value.Length > 0).Strict();

    public Option<string> Find(NameField field) => Fields.Find(entry => entry.Field == field).Map(static entry => entry.Value);

    public Seq<StandardName> Path
        => Fields.Partition(static entry => entry.Field.Required) switch {
            var (required, optional) => optional.Scan(toHashMap(required), static (prefix, entry) => prefix.Add(entry.Field, entry.Value))
                .Choose(fields => Validated(Standard, fields).ToOption()).Strict(),
        };

    private ReadOnlySpan<char> Value(int at) => Text.AsSpan(_values[at]);

    private Option<int> Sequence => Standard.SequenceAt < _values.Length ? FieldRole.Sequence.Rank(Value(Standard.SequenceAt)) : None;

    private (NamingStandard Standard, string Prefix) Series
        => (Standard, NameLayout.LastPresent(_values.AsSpan(0, Standard.SequenceAt)) is >= 0 and var last ? Text[.._values[last].End] : "");

    // --- [CONSTRUCTION]

    public static Fin<StandardName> Validated(NamingStandard standard, HashMap<NameField, string> fields)
        => Read(standard, standard.Layout.Compose(standard.Fields, fields))
            .Filter(name => name.Fields is var held && held.Count == fields.Count && held.ForAll(entry => fields.Find(entry.Field).Exists(value => string.Equals(value, entry.Value, StringComparison.Ordinal))))
            .Match<Fin<StandardName>>(Some: static name => name, None: () => Fault.Of(DraftingReason.NameBroken, fields));

    public static Fin<StandardName> From(NamingStandard standard, string text)
        => Read(standard, text).Match<Fin<StandardName>>(Some: static name => name, None: () => Fault.Of(DraftingReason.NameBroken, text));

    private static Option<StandardName> Read(NamingStandard standard, string text)
        => from values in standard.Layout.Split(standard, text)
           where Allowed(standard, text, values, 0)
           select new StandardName(standard, text, values);

    private static bool Allowed(NamingStandard standard, string text, ImmutableArray<System.Range> values, int at)
        => at == values.Length || (text.AsSpan(values[at]) switch {
            [] => !standard.Fields[at].Required,
            var value => standard.Fields[at].Allows(value),
        } && Allowed(standard, text, values, at + 1));

    // --- [SERIES]

    public static Fin<Seq<(TSheet Sheet, StandardName Number)>> Renumber<TSheet>(Seq<(TSheet Sheet, StandardName Number)> ordered, Seq<StandardName> others) {
        Seq<(TSheet Sheet, StandardName Number, Option<((NamingStandard Standard, string Prefix) Series, int Value)> Place)> rows =
            ordered.Map(static entry => (entry.Sheet, entry.Number, entry.Number.Sequence.Map(value => (entry.Number.Series, value)))).Strict();
        Dictionary<((NamingStandard Standard, string Prefix) Series, int Value), int> places = rows.Choose(static row => row.Place).Distinct()
            .GroupBy(static place => place.Series)
            .SelectMany(static series => series.Min(static place => place.Value) switch { var least => series.Select((place, index) => (Place: place, Next: least + index)) })
            .ToDictionary(static place => place.Place, static place => place.Next);
        return Every(rows.Map(row => row.Place.Match(Some: place => row.Number.Numbered(places[place]), None: () => row.Number).Map(number => (row.Sheet, Number: number))))
            .Bind(renumbered => renumbered.Map(static entry => entry.Number).Concat(in others).CountBy(static number => number).ToDictionary() switch {
                var taken => Every(renumbered.Map((entry, index) => Fault.Unless(taken[entry.Number] is 1, DraftingReason.NumberTaken, entry.Number, index).Map(_ => entry))),
            });
    }

    public static Seq<(TSheet Sheet, int Ordinal, int Count)> Positions<TSheet>(Seq<(TSheet Sheet, StandardName Number)> sheets)
        => toSeq(from series in sheets.OrderBy(static entry => entry.Number).GroupBy(static entry => entry.Number.Series)
                 let count = series.Count()
                 from item in series.Index()
                 select (item.Item.Sheet, item.Index + 1, count));

    private Fin<StandardName> Numbered(int value)
        => (Standard.Fields[Standard.SequenceAt], _values[Standard.SequenceAt]) switch {
            (var field, { Start.Value: var start, End.Value: var end }) => value.ToString(CultureInfo.InvariantCulture).PadLeft(end - start, '0') switch {
                var digits when digits.Length == end - start =>
                    Fault.Unless(field.Allows(digits), DraftingReason.NameBroken, digits).Map(_ => new StandardName(Standard, string.Concat(Text.AsSpan(0, start), digits, Text.AsSpan(end)), _values)),
                var digits => Validated(Standard, toHashMap(Fields).SetItem(field, digits)),
            },
        };

    private static Fin<Seq<T>> Every<T>(Seq<Fin<T>> results)
        => results.Partition() switch {
            ( { IsEmpty: true }, var values) => values,
            var (faults, _) => Error.Many(faults),
        };

    // --- [ORDER]

    public int CompareTo(StandardName? other)
        => other is null ? 1
        : CompareStandard(Standard, other.Standard) is var standard and not 0 ? standard
        : CompareFrom(other, 0);

    private int CompareFrom(StandardName other, int at)
        => at == _values.Length ? 0
        : (Value(at).IsEmpty, other.Value(at).IsEmpty) switch {
            (false, false) => Standard.Fields[at].Role.Compare(Value(at), other.Value(at)),
            var (left, right) => right.CompareTo(left),
        } is var order and not 0 ? order
        : CompareFrom(other, at + 1);

    private static int CompareStandard(NamingStandard left, NamingStandard right)
        => ReferenceEquals(left, right) ? 0
        : string.CompareOrdinal(left.Name, right.Name) is var name and not 0 ? name
        : left.Layout.OrderKey.CompareTo(right.Layout.OrderKey) is var layout and not 0 ? layout
        : left.Fields.Count.CompareTo(right.Fields.Count) is var count and not 0 ? count
        : left.Fields.Zip(right.Fields).Map(static pair => CompareField(pair.First, pair.Second)).Find(static order => order is not 0).IfNone(0);

    private static int CompareField(NameField left, NameField right)
        => string.CompareOrdinal(left.Key, right.Key) is var key and not 0 ? key
        : left.MinWidth.CompareTo(right.MinWidth) is var min and not 0 ? min
        : left.MaxWidth.CompareTo(right.MaxWidth) is var max and not 0 ? max
        : left.Required.CompareTo(right.Required) is var required and not 0 ? required
        : string.CompareOrdinal(left.Characters, right.Characters) is var characters and not 0 ? characters
        : FieldRole.Items.TakeWhile(item => item != left.Role).Count().CompareTo(FieldRole.Items.TakeWhile(item => item != right.Role).Count());

    public static bool operator <(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) < 0;
    public static bool operator <=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) <= 0;
    public static bool operator >(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) > 0;
    public static bool operator >=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) >= 0;

    public override string ToString() => Text;
}
