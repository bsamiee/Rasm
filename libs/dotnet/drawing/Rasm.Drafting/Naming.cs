using System.Collections.Generic;
using System.Globalization;

namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldRole {
    Code,
    Designator,
    Sequence,
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>(
    SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None,
    EqualityComparisonOperators = OperatorsGeneration.None, ComparisonOperators = OperatorsGeneration.None, SkipIComparable = true)]
[ValidationError<DraftingReason>]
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

public sealed record NameField(string Key, FieldRole Role, int MinWidth, Option<int> MaxWidth, Obligation Obligation, string Characters) {
    private static readonly FrozenDictionary<char, int> s_disciplines = Discipline.Items.Index().ToFrozenDictionary(static row => row.Item.Key[0], static row => row.Index);

    public int FirstNumber { get; init; }

    public bool Fits(int length) => length >= MinWidth && MaxWidth.ForAll(max => length <= max);

    public Option<int> Rank(ReadOnlySpan<char> value)
        => !Fits(value.Length) || value.ContainsAnyExcept(Characters) ? None
        : Role switch {
            FieldRole.Code => Some(0),
            FieldRole.Designator => value is [var letter, ..] && s_disciplines.TryGetValue(letter, out int rank) ? Some(rank) : None,
            FieldRole.Sequence => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int number) && number >= FirstNumber ? Some(number) : None,
        };
}

public closed record NameLayout {
    internal abstract (int Kind, char Symbol, Option<char> Suffix) Order { get; }
    internal abstract string Compose(Seq<NameField> fields, HashMap<NameField, string> entries);
    internal abstract Option<Seq<System.Range>> Split(Seq<NameField> fields, string text);

    public sealed record Delimited(char Separator) : NameLayout {
        internal override (int Kind, char Symbol, Option<char> Suffix) Order => (0, Separator, None);

        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries) => string.Join(Separator, fields.Map(entries.Find).Somes());

        internal override Option<Seq<System.Range>> Split(Seq<NameField> fields, string text) {
            System.Range[] tokens = new System.Range[fields.Count + 1];
            int count = text.AsSpan().Split(tokens, Separator);
            (int taken, Seq<System.Range> slots) = fields.Fold((Next: 0, Slots: Seq<System.Range>()), (state, field) =>
                state.Next < count && field.Fits(tokens[state.Next].End.Value - tokens[state.Next].Start.Value)
                    ? (state.Next + 1, state.Slots.Add(tokens[state.Next]))
                    : (state.Next, state.Slots.Add(default)));
            return taken == count ? Some(slots) : None;
        }
    }

    public sealed record Positional(char Pad, Option<char> SuffixSeparator = default) : NameLayout {
        internal override (int Kind, char Symbol, Option<char> Suffix) Order => (1, Pad, SuffixSeparator);

        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries) {
            Seq<Option<string>> values = fields.Map(entries.Find).Strict();
            int last = values.AsSpan().LastIndexOfAnyExcept(Option<string>.None);
            return string.Concat(values.Take(last + 1).Choose((index, entry) => index == fields.Count - 1
                ? entry.Map(text => SuffixSeparator.Map(separator => $"{separator}{text}").IfNone(text))
                : fields[index].MaxWidth.Map(width => entry.Map(text => text.PadRight(width, Pad)).IfNone(() => new string(Pad, width))) | entry));
        }

        internal override Option<Seq<System.Range>> Split(Seq<NameField> fields, string text)
            => fields.FoldM((Start: 0, Slots: Seq<System.Range>()), (state, field) => (text.Length - state.Start) switch {
                0 => Some((state.Start, state.Slots.Add(default))),
                var rest when state.Slots.Count == fields.Count - 1 && SuffixSeparator.Exists(separator => rest is 1 || text[state.Start] != separator) => None,
                _ when state.Slots.Count == fields.Count - 1 => Some((text.Length, state.Slots.Add((state.Start + SuffixSeparator.Count())..text.Length))),
                var rest when field.MaxWidth.IfNone(rest) is var width && width <= rest => text.AsSpan(state.Start, width).TrimEnd(Pad).Length switch {
                    0 when width == rest => None,
                    var length => Some((state.Start + width, state.Slots.Add(state.Start..(state.Start + length)))),
                },
                _ => Option<(int Start, Seq<System.Range> Slots)>.None,
            }).As().Map(static state => state.Slots);
    }
}

public sealed record NamingStandard {

    // --- [FIELDS]

    private NamingStandard(string name, NameLayout layout, Seq<NameField> fields)
        => (Name, Layout, Fields, SequenceAt) = (name, layout, fields.Strict(), fields.TakeWhile(static field => field.Role is not FieldRole.Sequence).Count());
    public string Name { get; }
    public NameLayout Layout { get; }
    public Seq<NameField> Fields { get; }
    internal int SequenceAt { get; }

    private const string Upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    private const string Letter = Upper + "abcdefghijklmnopqrstuvwxyz";
    private const string Digit = "0123456789";
    private const string UpperDigit = Upper + Digit;
    private const string UpperDigitTilde = UpperDigit + "~";
    private const string UpperDigitUnderscore = UpperDigit + "_";
    private const string LetterDigit = Letter + Digit;
    private const string LetterDigitUnderscore = LetterDigit + "_";

    // --- [SHEETS]

    public static readonly NamingStandard Uds = new("UDS", new NameLayout.Positional('-', '-'), [
        new("discipline", FieldRole.Designator, MinWidth: 1, MaxWidth: 2, Obligation.Mandatory, Upper),
        new("sheet-type", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Obligation.Mandatory, Digit),
        new("sequence", FieldRole.Sequence, MinWidth: 2, MaxWidth: 2, Obligation.Mandatory, Digit) { FirstNumber = 1 },
        new("suffix", FieldRole.Code, MinWidth: 1, MaxWidth: 3, Obligation.Optional, UpperDigit),
    ]);
    public static readonly NamingStandard Iso19650 = new("ISO 19650", new NameLayout.Delimited('-'), [
        new("project", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Mandatory, UpperDigit),
        new("originator", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Mandatory, UpperDigit),
        new("functional", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Mandatory, UpperDigit),
        new("spatial", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Mandatory, UpperDigit),
        new("form", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Mandatory, UpperDigit),
        new("discipline", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Mandatory, UpperDigit),
        new("number", FieldRole.Sequence, MinWidth: 1, MaxWidth: 9, Obligation.Mandatory, Digit),
    ]);

    // --- [LAYERS]

    public static readonly NamingStandard Ncs = new("NCS", new NameLayout.Delimited('-'), [
        new("discipline", FieldRole.Designator, MinWidth: 1, MaxWidth: 2, Obligation.Mandatory, Upper),
        new("major-group", FieldRole.Code, MinWidth: 4, MaxWidth: 4, Obligation.Mandatory, UpperDigitTilde),
        new("minor-group", FieldRole.Code, MinWidth: 4, MaxWidth: 4, Obligation.Optional, UpperDigitTilde),
        new("second-minor-group", FieldRole.Code, MinWidth: 4, MaxWidth: 4, Obligation.Optional, UpperDigitTilde),
        new("status", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Obligation.Optional, "ADEFMNTX123456789"),
    ]);
    public static readonly NamingStandard Iso13567 = new("ISO 13567", new NameLayout.Positional('-'), [
        new("agent", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Obligation.Mandatory, UpperDigitUnderscore),
        new("element", FieldRole.Code, MinWidth: 1, MaxWidth: 6, Obligation.Mandatory, UpperDigitUnderscore),
        new("presentation", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Obligation.Mandatory, UpperDigitUnderscore),
        new("status", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Obligation.Optional, UpperDigitUnderscore),
        new("sector", FieldRole.Code, MinWidth: 1, MaxWidth: 4, Obligation.Optional, UpperDigitUnderscore),
        new("phase", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Obligation.Optional, UpperDigitUnderscore),
        new("projection", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Obligation.Optional, UpperDigitUnderscore),
        new("scale", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Obligation.Optional, UpperDigitUnderscore),
        new("work-package", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Obligation.Optional, UpperDigitUnderscore),
        new("user-defined", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Optional, LetterDigitUnderscore),
    ]);
    public static readonly NamingStandard AecUk = new("AEC (UK)", new NameLayout.Delimited('-'), [
        new("role", FieldRole.Code, MinWidth: 1, MaxWidth: 2, Obligation.Mandatory, UpperDigit),
        new("classification", FieldRole.Code, MinWidth: 5, MaxWidth: None, Obligation.Mandatory, LetterDigitUnderscore),
        new("presentation", FieldRole.Code, MinWidth: 1, MaxWidth: 1, Obligation.Mandatory, "DHMPTX"),
        new("description", FieldRole.Code, MinWidth: 1, MaxWidth: None, Obligation.Mandatory, LetterDigit),
        new("view", FieldRole.Code, MinWidth: 3, MaxWidth: 3, Obligation.Optional, Letter),
    ]);

    // --- [STANDARDS]

    [MethodShape]
    public static Fin<NamingStandard> Validated(string name, NameLayout layout, Seq<NameField> fields)
        => (guard<Error>(!string.IsNullOrWhiteSpace(name), () => new DraftingReason.Blank(name)).ToFin(),
            guard<Error>(!fields.IsEmpty, () => new DraftingReason.NoEntries(name)).ToFin(),
            guard<Error>(fields.Select(static field => field.Key).ToHashSet(StringComparer.Ordinal).Count == fields.Count
                && fields.Filter(static field => field.Role is FieldRole.Sequence).Count <= 1, () => new DraftingReason.Repeated(fields.Map(static field => field.Key))).ToFin(),
            fields.Map(static (field, index) => guard<Error>(
                field.MinWidth >= 1 && field.MaxWidth.ForAll(max => max >= field.MinWidth)
                && (field.Role, field.FirstNumber) is (FieldRole.Sequence, >= 0) or (FieldRole.Code or FieldRole.Designator, 0)
                && !string.IsNullOrWhiteSpace(field.Key) && Enum.IsDefined(field.Obligation),
                () => new DraftingReason.InvalidField(field, index)).ToFin()).Traverse(static held => held).As())
            .Apply((_, _, _, _) => new NamingStandard(name.Trim(), layout, fields)).As();

    internal int CompareTo(NamingStandard other)
        => ReferenceEquals(this, other) ? 0
        : string.CompareOrdinal(Name, other.Name) is var name and not 0 ? name
        : (Layout.Order, Fields.Count).CompareTo((other.Layout.Order, other.Fields.Count)) is var shape and not 0 ? shape
        : Fields.AsEnumerable().Zip(other.Fields, static (left, right) =>
            string.CompareOrdinal(left.Key, right.Key) is var key and not 0 ? key
            : (left.MinWidth, left.MaxWidth, left.Obligation, left.Role, left.FirstNumber)
                .CompareTo((right.MinWidth, right.MaxWidth, right.Obligation, right.Role, right.FirstNumber)) is var bounds and not 0 ? bounds
            : string.CompareOrdinal(left.Characters, right.Characters)).FirstOrDefault(static order => order is not 0);
}

public sealed record StandardName : IComparable<StandardName> {

    // --- [FIELDS]

    private readonly Seq<(System.Range Slot, Option<int> Rank)> _parts;

    private StandardName(NamingStandard standard, string text, Seq<(System.Range Slot, Option<int> Rank)> parts) {
        (Standard, Text, _parts) = (standard, text, parts);
        Series = (standard, text[..parts.Take(standard.SequenceAt).Fold(0, static (end, part) => int.Max(end, part.Slot.End.Value))]);
        Place = parts.At(standard.SequenceAt).Bind(static part => part.Rank).Map(value => (Series, value));
    }

    public NamingStandard Standard { get; }
    public string Text { get; }

    public Seq<(NameField Field, string Value)> Fields => _parts.Choose((index, part) => part.Rank.Map(_ => (Standard.Fields[index], Text[part.Slot]))).Strict();

    public Option<string> Find(NameField field) => Standard.Fields.AsSpan().IndexOf(field) is >= 0 and var at && _parts[at].Rank.IsSome ? Text[_parts[at].Slot] : None;

    public Seq<StandardName> Path {
        get {
            (Seq<(NameField Field, string Value)> required, Seq<(NameField Field, string Value)> optional) =
                Fields.Partition(static entry => entry.Field.Obligation is Obligation.Mandatory);
            return optional.Scan(toHashMap(required), static (prefix, entry) => prefix.Add(entry.Field, entry.Value))
                .Choose(fields => Validated(Standard, fields).ToOption()).Strict();
        }
    }

    [MethodShape]
    public static Fin<StandardName> Validated(NamingStandard standard, HashMap<NameField, string> fields)
        => From(standard, standard.Layout.Compose(standard.Fields, fields)).ToOption().Filter(name => toHashMap(name.Fields) == fields)
            .Match<Fin<StandardName>>(Some: static name => name, None: () => new DraftingReason.Ambiguous(standard, fields));

    public static Fin<StandardName> From(NamingStandard standard, string text)
        => standard.Layout.Split(standard.Fields, text)
            .Map(slots => slots.Map((slot, index) => (Slot: slot, Rank: standard.Fields[index].Rank(text.AsSpan(slot)))).Strict())
            .Filter(parts => standard.Fields.Zip(parts).ForAll(static pair => pair.Second.Rank.IsSome
                || (pair.First.Obligation is Obligation.Optional && pair.Second.Slot.Start.Equals(pair.Second.Slot.End))))
            .Match<Fin<StandardName>>(Some: parts => new StandardName(standard, text, parts), None: () => new DraftingReason.NameBroken(standard, text));

    // --- [SERIES]

    private (NamingStandard Standard, string Prefix) Series { get; }
    private Option<((NamingStandard Standard, string Prefix) Series, int Value)> Place { get; }

    public static Fin<Seq<(TSheet Sheet, StandardName Number)>> Renumber<TSheet>(Seq<(TSheet Sheet, StandardName Number)> ordered, Seq<StandardName> others) {
        Dictionary<((NamingStandard Standard, string Prefix) Series, int Value), int> places = ordered.Choose(static entry => entry.Number.Place).Distinct()
            .GroupBy(static place => place.Series)
            .SelectMany(static series => {
                int least = series.Min(static place => place.Value);
                return series.Select((place, index) => (place, least + index));
            })
            .ToDictionary();
        (Seq<Error> faults, Seq<(TSheet Sheet, StandardName Number)> renumbered) = ordered.Map(entry => entry.Number.Place
            .Map(place => (place.Value, Next: places[place])).Filter(static move => move.Next != move.Value)
            .Map(move => {
                StandardName number = entry.Number;
                int index = number.Standard.SequenceAt;
                System.Range slot = number._parts[index].Slot;
                int width = slot.End.Value - slot.Start.Value;
                string digits = move.Next.ToString(CultureInfo.InvariantCulture).PadLeft(width, '0');
                return digits.Length == width
                    ? From(number.Standard, string.Concat(number.Text.AsSpan(..slot.Start), digits, number.Text.AsSpan(slot.End..)))
                        .Bind(held => guard<Error>(held._parts[index].Slot.Equals(slot), () => new DraftingReason.NameBroken(number.Standard, held.Text)).ToFin().Map(_ => held))
                    : Validated(number.Standard, toHashMap(number.Fields).SetItem(number.Standard.Fields[index], digits));
            }).IfNone(entry.Number).Map(number => (entry.Sheet, Number: number))).Partition();
        Dictionary<StandardName, int> taken = renumbered.Map(static entry => entry.Number).Concat(in others).CountBy(static number => number).ToDictionary();
        return faults.IsEmpty
            ? renumbered.Choose((index, entry) => taken[entry.Number] is 1 ? None : Some<Error>(new DraftingReason.NumberTaken(entry.Number, index))) switch {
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

    // --- [ORDER]

    public int CompareTo(StandardName? other)
        => other is null ? 1
        : Standard.CompareTo(other.Standard) is var standard and not 0 ? standard
        : _parts.AsEnumerable().Zip(other._parts, (left, right) => left.Rank.CompareTo(right.Rank) is var rank and not 0
            ? rank
            : Text.AsSpan(left.Slot).SequenceCompareTo(other.Text.AsSpan(right.Slot))).FirstOrDefault(static order => order is not 0);

    public static bool operator <(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) < 0;
    public static bool operator <=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) <= 0;
    public static bool operator >(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) > 0;
    public static bool operator >=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) >= 0;

    public override string ToString() => Text;
}
