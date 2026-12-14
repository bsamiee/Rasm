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
    private static readonly string s_designators = string.Concat(Discipline.Items.Select(static item => item.Key));

    public static readonly FieldRole Code = new(static _ => Some(0));
    public static readonly FieldRole Designator = new(static designator => designator is [var letter, ..] && s_designators.IndexOf(letter, StringComparison.Ordinal) is >= 0 and var rank ? Some(rank) : None);
    public static readonly FieldRole Sequence = new(static value => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int sequence) ? Some(sequence) : None);

    [UseDelegateFromConstructor]
    public partial Option<int> Rank(ReadOnlySpan<char> value);

    internal int Place => Items.TakeWhile(role => role != this).Count();

    public int Compare(ReadOnlySpan<char> left, ReadOnlySpan<char> right) => Rank(left).CompareTo(Rank(right)) is var order and not 0 ? order : left.SequenceCompareTo(right);
}

[RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record NameLayout {
    internal abstract (int Kind, char Symbol) Order { get; }
    internal abstract string Compose(Seq<NameField> fields, HashMap<NameField, string> entries);
    internal abstract Option<Seq<System.Range>> Split(Seq<NameField> fields, string text);

    public sealed record Delimited(char Separator) : NameLayout {
        internal override (int Kind, char Symbol) Order => (0, Separator);
        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries)
            => string.Join(Separator, fields.Map(entries.Find).Somes());
        internal override Option<Seq<System.Range>> Split(Seq<NameField> fields, string text)
            => Some(fields.Fold((Start: 0, Slots: Seq<System.Range>()), (state, field) =>
                    (text.IndexOf(Separator, int.Min(state.Start, text.Length)) is >= 0 and var found ? found : text.Length) is var end && field.Fits(end - state.Start)
                        ? (end + 1, state.Slots.Add(state.Start..end))
                        : (state.Start, state.Slots.Add(default))))
                .Filter(state => state.Start > text.Length)
                .Map(static state => state.Slots);
    }

    public sealed record Positional(char Pad) : NameLayout {
        internal override (int Kind, char Symbol) Order => (1, Pad);
        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries)
            => string.Concat(fields
                .Map((field, index) => (Entry: entries.Find(field), Width: index == fields.Count - 1 ? 0 : field.MaxWidth.IfNone(0)))
                .AsEnumerable().Reverse().SkipWhile(static slot => slot.Entry.IsNone).Reverse()
                .Select(slot => slot.Entry.Match(Some: entry => entry.PadRight(slot.Width, Pad), None: () => new string(Pad, slot.Width))));
        internal override Option<Seq<System.Range>> Split(Seq<NameField> fields, string text)
            => fields.FoldM((Start: 0, Slots: Seq<System.Range>()), (state, field) => (text.Length - state.Start) switch {
                0 => Some((state.Start, state.Slots.Add(default))),
                _ when fields.Last == field => Some((text.Length, state.Slots.Add(state.Start..text.Length))),
                var rest when field.MaxWidth.IfNone(rest) is var width && width <= rest => text.AsSpan(state.Start, width).TrimEnd(Pad).Length switch {
                    0 when width == rest => None,
                    var length => Some((state.Start + width, state.Slots.Add(state.Start..(state.Start + length)))),
                },
                _ => Option<(int Start, Seq<System.Range> Slots)>.None,
            }).As().Map(static state => state.Slots);
    }
}

public sealed record NamingStandard {
    private NamingStandard(string name, NameLayout layout, Seq<NameField> fields)
        => (Name, Layout, Fields, SequenceAt) = (name, layout, fields, fields.TakeWhile(static field => field.Role != FieldRole.Sequence).Count());
    public string Name { get; }
    public NameLayout Layout { get; }
    public Seq<NameField> Fields { get; }
    internal int SequenceAt { get; }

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
         Fault.Unless(!fields.IsEmpty, DraftingReason.NoEntries, name),
         Fault.Unless(fields.Select(static field => field.Key).ToHashSet(StringComparer.Ordinal).Count == fields.Count && fields.Filter(static field => field.Role == FieldRole.Sequence).Count <= 1, DraftingReason.Repeated, fields.Map(static field => field.Key)),
         fields.Map(static (field, index) => Fault.Unless(field.MinWidth >= 1 && field.MaxWidth.ForAll(max => max >= field.MinWidth), DraftingReason.NameBroken, (field.MinWidth, field.MaxWidth), index)).Traverse(static held => held).As())
            .Apply((_, _, _, _) => new NamingStandard(name.Trim(), layout, fields)).As();

    internal int CompareTo(NamingStandard other)
        => ReferenceEquals(this, other) ? 0
        : string.CompareOrdinal(Name, other.Name) is var name and not 0 ? name
        : (Layout.Order, Fields.Count).CompareTo((other.Layout.Order, other.Fields.Count)) is var shape and not 0 ? shape
        : Fields.AsEnumerable().Zip(other.Fields, static (left, right) =>
            string.CompareOrdinal(left.Key, right.Key) is var key and not 0 ? key
            : (left.MinWidth, left.MaxWidth, left.Required, left.Role.Place).CompareTo((right.MinWidth, right.MaxWidth, right.Required, right.Role.Place)) is var bounds and not 0 ? bounds
            : string.CompareOrdinal(left.Characters, right.Characters)).FirstOrDefault(static order => order is not 0);
}

public sealed record NameField(string Key, FieldRole Role, int MinWidth, Option<int> MaxWidth, bool Required, string Characters) {
    public bool Fits(int length) => length >= MinWidth && MaxWidth.ForAll(max => length <= max);
    public bool Allows(ReadOnlySpan<char> value) => Fits(value.Length) && !value.ContainsAnyExcept(Characters) && Role.Rank(value).IsSome;
}

public sealed record StandardName : IComparable<StandardName> {
    private readonly Seq<System.Range> _slots;
    private StandardName(NamingStandard standard, string text, Seq<System.Range> slots) => (Standard, Text, _slots) = (standard, text, slots);
    public NamingStandard Standard { get; }
    public string Text { get; }

    public Seq<(NameField Field, string Value)> Fields
        => Standard.Fields.Map((held, at) => (Field: held, Value: Text[_slots[at]])).Filter(static entry => entry.Value.Length > 0).Strict();

    public Option<string> Find(NameField field)
        => Standard.Fields.AsSpan().IndexOf(field) is >= 0 and var at && Text[_slots[at]] is { Length: > 0 } value ? value : None;

    public Seq<StandardName> Path
        => Fields.Filter(static entry => !entry.Field.Required)
            .Scan(toHashMap(Fields.Filter(static entry => entry.Field.Required)), static (prefix, entry) => prefix.Add(entry.Field, entry.Value))
            .Choose(fields => Validated(Standard, fields).ToOption()).Strict();

    public static Fin<StandardName> Validated(NamingStandard standard, HashMap<NameField, string> fields)
        => From(standard, standard.Layout.Compose(standard.Fields, fields)).ToOption().Filter(name => toHashMap(name.Fields) == fields)
            .Match<Fin<StandardName>>(Some: static name => name, None: () => Fault.Of(DraftingReason.NameBroken, fields));

    public static Fin<StandardName> From(NamingStandard standard, string text)
        => standard.Layout.Split(standard.Fields, text)
            .Filter(slots => standard.Fields.Zip(slots).ForAll(pair => text.AsSpan(pair.Second) switch { [] => !pair.First.Required, var value => pair.First.Allows(value) }))
            .Match<Fin<StandardName>>(Some: slots => new StandardName(standard, text, slots), None: () => Fault.Of(DraftingReason.NameBroken, text));

    public static Fin<Seq<(TSheet Sheet, StandardName Number)>> Renumber<TSheet>(Seq<(TSheet Sheet, StandardName Number)> ordered, Seq<StandardName> others) {
        Dictionary<((NamingStandard Standard, string Prefix) Series, int Value), int> places = ordered.Choose(static entry => entry.Number.Place).Distinct()
            .GroupBy(static place => place.Series)
            .SelectMany(static series => {
                int least = series.Min(static place => place.Value);
                return series.Select((place, index) => (place, least + index));
            })
            .ToDictionary();
        (Seq<Error> faults, Seq<(TSheet Sheet, StandardName Number)> renumbered) = ordered.Map(entry => entry.Number.Place.Map(place => entry.Number.Numbered(places[place])).IfNone(entry.Number).Map(number => (entry.Sheet, Number: number))).Partition();
        Dictionary<StandardName, int> taken = renumbered.Map(static entry => entry.Number).Concat(in others).CountBy(static number => number).ToDictionary();
        return faults.IsEmpty
            ? renumbered.Choose((index, entry) => taken[entry.Number] is 1 ? None : Some<Error>(Fault.Of(DraftingReason.NumberTaken, entry.Number, index))) switch {
                { IsEmpty: true } => renumbered,
                var conflicts => Error.Many(conflicts),
            }
            : Error.Many(faults);
    }

    public static Seq<(TSheet Sheet, int Ordinal, int Count)> Positions<TSheet>(Seq<(TSheet Sheet, StandardName Number)> sheets)
        => toSeq(from series in sheets.OrderBy(static entry => entry.Number).GroupBy(static entry => entry.Number.Series)
                 let count = series.Count()
                 from item in series.Index()
                 select (item.Item.Sheet, item.Index + 1, count));

    public int CompareTo(StandardName? other)
        => other is null ? 1 : Standard.CompareTo(other.Standard) is var standard and not 0 ? standard : CompareFrom(other, 0);

    private int CompareFrom(StandardName other, int at)
        => at == _slots.Count ? 0
        : Standard.Fields[at].Role.Compare(Text.AsSpan(_slots[at]), other.Text.AsSpan(other._slots[at])) is var order and not 0 ? order
        : CompareFrom(other, at + 1);

    public static bool operator <(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) < 0;
    public static bool operator <=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) <= 0;
    public static bool operator >(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) > 0;
    public static bool operator >=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) >= 0;

    public override string ToString() => Text;

    private (NamingStandard Standard, string Prefix) Series
        => (Standard, Text[.._slots.Take(Standard.SequenceAt).Fold(0, static (end, slot) => int.Max(end, slot.End.Value))]);

    private Option<((NamingStandard Standard, string Prefix) Series, int Value)> Place
        => _slots.At(Standard.SequenceAt).Bind(slot => FieldRole.Sequence.Rank(Text.AsSpan(slot))).Map(value => (Series, value));

    private Fin<StandardName> Numbered(int value)
        => _slots[Standard.SequenceAt] switch {
            { Start.Value: var start, End.Value: var end } => value.ToString(CultureInfo.InvariantCulture).PadLeft(end - start, '0') switch {
                var digits when digits.Length == end - start => From(Standard, string.Concat(Text.AsSpan(0, start), digits, Text.AsSpan(end))),
                var digits => Validated(Standard, toHashMap(Fields).SetItem(Standard.Fields[Standard.SequenceAt], digits)),
            },
        };
}
