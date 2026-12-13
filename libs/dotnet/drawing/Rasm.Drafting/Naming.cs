using System.Collections.Generic;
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
    public static readonly FieldRole Code = new(static _ => Some(0));
    public static readonly FieldRole Designator = new(static designator =>
        Some(Discipline.Items.TakeWhile(item => !designator.StartsWith(item.Key, StringComparison.Ordinal)).Count()).Filter(static rank => rank < Discipline.Items.Count));
    public static readonly FieldRole Sequence = new(static value => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int sequence) ? Some(sequence) : None);

    [UseDelegateFromConstructor]
    public partial Option<int> Rank(string value);

    public int Compare(string left, string right) => Rank(left).CompareTo(Rank(right)) is var order and not 0 ? order : string.CompareOrdinal(left, right);
}

[RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record NameLayout {
    internal abstract (int Kind, char Symbol) OrderKey { get; }
    internal abstract string Compose(Seq<NameField> fields, HashMap<NameField, string> entries);
    internal abstract Option<HashMap<NameField, string>> Split(Seq<NameField> fields, string text);

    public sealed record Delimited(char Separator) : NameLayout {
        internal override (int Kind, char Symbol) OrderKey => (0, Separator);
        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries)
            => string.Join(Separator, fields.Map(entries.Find).Somes());
        internal override Option<HashMap<NameField, string>> Split(Seq<NameField> fields, string text)
            => Some(fields.Fold(
                    (Tokens: toSeq(text.Split(Separator)), Entries: HashMap<NameField, string>()),
                    static (state, field) => state.Tokens.Head.Filter(token => field.Fits(token.Length)).Match(Some: token => (state.Tokens.Tail, state.Entries.Add(field, token)), None: () => state)))
                .Filter(static state => state.Tokens.IsEmpty)
                .Map(static state => state.Entries);
    }

    public sealed record Positional(char Pad) : NameLayout {
        internal override (int Kind, char Symbol) OrderKey => (1, Pad);
        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries)
            => string.Concat(fields
                .Map((field, index) => (Entry: entries.Find(field), Width: index == fields.Count - 1 ? 0 : field.MaxWidth.IfNone(0)))
                .AsEnumerable().Reverse().SkipWhile(static slot => slot.Entry.IsNone).Reverse()
                .Select(slot => slot.Entry.Match(Some: entry => entry.PadRight(slot.Width, Pad), None: () => new string(Pad, slot.Width))));
        internal override Option<HashMap<NameField, string>> Split(Seq<NameField> fields, string text)
            => from sliced in fields.Init.FoldM(
                    (Offset: 0, Entries: HashMap<NameField, string>()),
                    (state, field) => field.MaxWidth.IfNone(text.Length - state.Offset) switch {
                        _ when state.Offset == text.Length => Some(state),
                        var width when width > text.Length - state.Offset => None,
                        var width => text.AsSpan(state.Offset, width).TrimEnd(Pad) switch {
                            var value => Some((state.Offset + width, value.IsEmpty ? state.Entries : state.Entries.Add(field, value.ToString()))),
                        },
                    }).As()
               from last in fields.Last
               select sliced.Offset == text.Length ? sliced.Entries : sliced.Entries.Add(last, text[sliced.Offset..]);
    }
}

public sealed record NamingStandard {
    private NamingStandard(string name, NameLayout layout, Seq<NameField> fields) => (Name, Layout, Fields) = (name, layout, fields);
    public string Name { get; }
    public NameLayout Layout { get; }
    public Seq<NameField> Fields { get; }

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
    public bool Allows(string value) => Fits(value.Length) && !value.AsSpan().ContainsAnyExcept(Characters) && Role.Rank(value).IsSome;
}

[ComplexValueObject(SkipFactoryMethods = true, SkipToString = true)]
public sealed partial class StandardName : IComparable<StandardName> {
    public NamingStandard Standard { get; }
    public HashMap<NameField, string> Fields { get; }

    public string Text => Standard.Layout.Compose(Standard.Fields, Fields);

    public Seq<StandardName> Path
        => Standard.Fields.Filter(static nameField => !nameField.Required)
            .Map(nameField => Fields.Find(nameField).Map(value => (Field: nameField, Value: value))).Somes()
            .Scan(Fields.Filter(static (nameField, _) => nameField.Required), static (prefix, entry) => prefix.Add(entry.Field, entry.Value))
            .Map(fields => Validated(Standard, fields).ToOption()).Somes();

    public static Fin<StandardName> Validated(NamingStandard standard, HashMap<NameField, string> fields)
        => Fault.Unless(
                standard.Fields.ForAll(field => fields.Find(field).Match(Some: field.Allows, None: () => !field.Required))
                    && standard.Layout.Split(standard.Fields, standard.Layout.Compose(standard.Fields, fields)) == Some(fields),
                DraftingReason.NameBroken, fields)
            .Map(_ => new StandardName(standard, fields));

    public static Fin<StandardName> From(NamingStandard standard, string text)
        => from fields in standard.Layout.Split(standard.Fields, text).ToFin(Fault.Of(DraftingReason.NameBroken, text))
           from name in Validated(standard, fields)
           from canonical in Fault.Unless(string.Equals(name.Text, text, StringComparison.Ordinal), DraftingReason.NameBroken, text)
           select name;

    public static Fin<Seq<(TSheet Sheet, StandardName Number)>> Renumber<TSheet>(Seq<(TSheet Sheet, StandardName Number)> ordered, Seq<StandardName> others) {
        Seq<(TSheet Sheet, StandardName Number, (NamingStandard Standard, HashMap<NameField, string> Fields) Series, Option<(NameField Field, string Text, int Value)> Sequence)> rows =
            ordered.Map(static entry => (entry.Sheet, entry.Number, entry.Number.Series, entry.Number.Sequence)).Strict();
        Dictionary<(NamingStandard Standard, HashMap<NameField, string> Fields), HashMap<int, int>> series = rows.Map(static row => row.Sequence.Map(sequence => (row.Series, sequence.Value))).Somes().Distinct()
            .GroupBy(static entry => entry.Series)
            .ToDictionary(static group => group.Key, static group => group.Min(static entry => entry.Value) switch { var minimum => toHashMap(group.Select((entry, index) => (entry.Value, minimum + index))) });
        return from renumbered in rows.Map(row => row.Sequence.Map(sequence => Validated(row.Number.Standard, row.Number.Fields.SetItem(sequence.Field,
                       series[row.Series][sequence.Value].ToString(CultureInfo.InvariantCulture).PadLeft(sequence.Text.Length, '0')))).IfNone(row.Number).Map(number => (row.Sheet, Number: number)))
                   .Traverse(static held => held).As()
               let taken = renumbered.Map(static entry => entry.Number).Concat(in others).CountBy(static number => number).ToDictionary()
               from _ in renumbered.Map((entry, index) => Fault.Unless(taken[entry.Number] is 1, DraftingReason.NumberTaken, entry.Number.Text, index)).Traverse(static held => held).As()
               select renumbered;
    }

    public static Seq<(TSheet Sheet, int Ordinal, int Count)> Positions<TSheet>(Seq<(TSheet Sheet, StandardName Number)> sheets)
        => toSeq(from series in sheets.OrderBy(static entry => entry.Number).GroupBy(static entry => entry.Number.Series)
                 let count = series.Count()
                 from item in series.Index()
                 select (item.Item.Sheet, item.Index + 1, count));

    public int CompareTo(StandardName? other)
        => other is null ? 1
        : CompareStandard(Standard, other.Standard) is var standard and not 0 ? standard
        : Standard.Fields.Map(field => (Fields.Find(field).Case, other.Fields.Find(field).Case) switch { (string left, string right) => field.Role.Compare(left, right), (string, _) => 1, (_, string) => -1, _ => 0 })
            .Find(static order => order is not 0).IfNone(0);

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

    private (NamingStandard Standard, HashMap<NameField, string> Fields) Series
        => (Standard, toHashMap(Standard.Fields.TakeWhile(static nameField => nameField.Role != FieldRole.Sequence)
            .Map(nameField => Fields.Find(nameField).Map(value => (nameField, value))).Somes()));

    private Option<(NameField Field, string Text, int Value)> Sequence
        => from nameField in Standard.Fields.Find(static nameField => nameField.Role == FieldRole.Sequence)
           from text in Fields.Find(nameField)
           from value in nameField.Role.Rank(text)
           select (nameField, text, value);
}
