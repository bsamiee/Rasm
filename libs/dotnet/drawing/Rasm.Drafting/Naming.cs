using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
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

    public Option<int> Rank(ReadOnlySpan<char> value) => !Fits(value.Length) || value.ContainsAnyExcept(Characters) ? None : Score(value);

    internal Option<int> Rank(ReadOnlySpan<char> value, SearchValues<char> allowed) => !Fits(value.Length) || value.ContainsAnyExcept(allowed) ? None : Score(value);

    private Option<int> Score(ReadOnlySpan<char> value)
        => Role switch {
            FieldRole.Code => Some(0),
            FieldRole.Designator => value is [var letter, ..] && s_disciplines.TryGetValue(letter, out int rank) ? Some(rank) : None,
            FieldRole.Sequence => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int number) && number >= FirstNumber ? Some(number) : None,
        };
}

public closed record NameLayout {
    internal abstract (int Kind, char Symbol, Option<char> Suffix) Order { get; }
    internal abstract bool FitsInPlace(ReadOnlySpan<char> value);
    internal abstract string Compose(Seq<NameField> fields, HashMap<NameField, string> entries);
    internal abstract Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(
        ImmutableArray<NameField> fields, ImmutableArray<SearchValues<char>> allowed, string text);

    public sealed record Delimited(char Separator) : NameLayout {
        internal override (int Kind, char Symbol, Option<char> Suffix) Order => (0, Separator, None);
        internal override bool FitsInPlace(ReadOnlySpan<char> value) => !value.Contains(Separator);

        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries) => string.Join(Separator, fields.Map(entries.Find).Somes());

        internal override Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(
            ImmutableArray<NameField> fields, ImmutableArray<SearchValues<char>> allowed, string text) {
            Span<System.Range> tokens = fields.Length < 32 ? stackalloc System.Range[fields.Length + 1] : new System.Range[fields.Length + 1];
            int count = text.AsSpan().Split(tokens, Separator);
            return count <= fields.Length ? MatchTokens(fields, allowed, text.AsSpan(), tokens, count, 0, 0, []) : None;
        }

        private static Option<Seq<(System.Range Slot, Option<int> Rank)>> MatchTokens(
            ImmutableArray<NameField> fields, ImmutableArray<SearchValues<char>> allowed,
            ReadOnlySpan<char> text, ReadOnlySpan<System.Range> tokens, int tokenCount,
            int fieldIndex, int tokenIndex, Seq<(System.Range Slot, Option<int> Rank)> parts)
            => fieldIndex == fields.Length
                ? tokenIndex == tokenCount ? Some(parts) : None
            : tokenIndex < tokenCount && fields[fieldIndex].Rank(text[tokens[tokenIndex]], allowed[fieldIndex]) is { IsSome: true } rank
                && MatchTokens(fields, allowed, text, tokens, tokenCount, fieldIndex + 1, tokenIndex + 1, parts.Add((tokens[tokenIndex], rank))) is { IsSome: true } matched
                ? matched
            : fields[fieldIndex].Obligation switch {
                Obligation.Optional => MatchTokens(fields, allowed, text, tokens, tokenCount, fieldIndex + 1, tokenIndex, parts.Add((default, None))),
                Obligation.Mandatory => None,
            };
    }

    public sealed record Positional(char Pad, Option<char> SuffixSeparator = default) : NameLayout {
        internal override (int Kind, char Symbol, Option<char> Suffix) Order => (1, Pad, SuffixSeparator);
        internal override bool FitsInPlace(ReadOnlySpan<char> value) => value.Length > 0 && value[^1] != Pad;

        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries) {
            Seq<Option<string>> values = fields.Map(entries.Find).Strict();
            int last = values.AsSpan().LastIndexOfAnyExcept(Option<string>.None);
            return string.Concat(values.Take(last + 1).Choose((index, entry) => index == fields.Count - 1
                ? entry.Map(text => SuffixSeparator.Map(separator => $"{separator}{text}").IfNone(text))
                : fields[index].MaxWidth.Map(width => entry.Map(text => text.PadRight(width, Pad)).IfNone(() => new string(Pad, width))) | entry));
        }

        internal override Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(
            ImmutableArray<NameField> fields, ImmutableArray<SearchValues<char>> allowed, string text)
            => MatchSlices(fields, allowed, text.AsSpan(), 0, 0, []);

        private Option<Seq<(System.Range Slot, Option<int> Rank)>> MatchSlices(
            ImmutableArray<NameField> fields, ImmutableArray<SearchValues<char>> allowed,
            ReadOnlySpan<char> text, int fieldIndex, int start, Seq<(System.Range Slot, Option<int> Rank)> parts)
            => fieldIndex == fields.Length
                ? start == text.Length ? Some(parts) : None
            : (text.Length - start) switch {
                0 => fields[fieldIndex].Obligation switch {
                    Obligation.Optional => MatchSlices(fields, allowed, text, fieldIndex + 1, start, parts.Add((default, None))),
                    Obligation.Mandatory => None,
                },
                var rest when fieldIndex == fields.Length - 1 =>
                    text[start] switch {
                        var head when SuffixSeparator.Exists(separator => rest is 1 || head != separator) => None,
                        _ => fields[fieldIndex].Rank(text[(start + SuffixSeparator.Count())..], allowed[fieldIndex]) is { IsSome: true } rank
                            ? Some(parts.Add(((start + SuffixSeparator.Count())..text.Length, rank)))
                            : None,
                    },
                var rest => fields[fieldIndex].MaxWidth.IfNone(rest) switch {
                    var width when width > rest => None,
                    var width => text.Slice(start, width).TrimEnd(Pad).Length switch {
                        0 when width == rest => None,
                        0 => fields[fieldIndex].Obligation switch {
                            Obligation.Optional => MatchSlices(fields, allowed, text, fieldIndex + 1, start + width, parts.Add((start..start, None))),
                            Obligation.Mandatory => None,
                        },
                        var length => fields[fieldIndex].Rank(text.Slice(start, length), allowed[fieldIndex]) is { IsSome: true } rank
                            ? MatchSlices(fields, allowed, text, fieldIndex + 1, start + width, parts.Add((start..(start + length), rank)))
                            : None,
                    },
                },
            };
    }
}

public sealed record NamingStandard {

    // --- [FIELDS]

    private NamingStandard(string name, NameLayout layout, Seq<NameField> fields) {
        Seq<NameField> strict = fields.Strict();
        ImmutableArray<NameField> array = [.. strict];
        (Name, Layout, Fields, FieldArray) = (name, layout, strict, array);
        Allowed = [.. array.Select(static field => SearchValues.Create(field.Characters))];
        SequenceAt = strict.TakeWhile(static field => field.Role is not FieldRole.Sequence).Count();
        DesignatorAt = array.Index().Where(static row => row.Item.Role is FieldRole.Designator).Select(static row => Some(row.Index)).FirstOrDefault();
        _fieldIndices = array.Index().ToFrozenDictionary(static row => row.Item.Key, static row => row.Index, StringComparer.Ordinal);
        _hashCode = array.Aggregate(HashCode.Combine(name, layout), static (hash, field) => HashCode.Combine(hash, field));
    }

    public string Name { get; }
    public NameLayout Layout { get; }
    public Seq<NameField> Fields { get; }
    internal ImmutableArray<NameField> FieldArray { get; }
    internal ImmutableArray<SearchValues<char>> Allowed { get; }
    internal int SequenceAt { get; }
    internal Option<int> DesignatorAt { get; }
    private readonly FrozenDictionary<string, int> _fieldIndices;
    private readonly int _hashCode;

    public Option<NameField> Field(string key) => _fieldIndices.TryGetValue(key, out int index) ? FieldArray[index] : None;
    internal Option<int> FieldIndex(string key) => _fieldIndices.TryGetValue(key, out int index) ? Some(index) : None;

    public bool Equals([NotNullWhen(true)] NamingStandard? other)
        => other is not null && (ReferenceEquals(this, other)
            || (_hashCode == other._hashCode && string.Equals(Name, other.Name, StringComparison.Ordinal) && Layout.Equals(other.Layout)
                && FieldArray.AsSpan().SequenceEqual(other.FieldArray.AsSpan())));

    public override int GetHashCode() => _hashCode;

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
    public static Fin<NamingStandard> Validated(string name, NameLayout layout, Seq<NameField> fields) {
        Seq<string> duplicateKeys = toSeq(fields.GroupBy(static field => field.Key, StringComparer.Ordinal)
            .Where(static group => group.Skip(1).Any())
            .Select(static group => group.Key)).Strict();
        Seq<string> sequences = fields.Filter(static field => field.Role is FieldRole.Sequence).Map(static field => field.Key).Strict();
        Seq<string> repeated = (duplicateKeys + (sequences.Count > 1 ? sequences : [])).Distinct().Strict();
        return (guard<Error>(!string.IsNullOrWhiteSpace(name), () => new DraftingReason.Blank(name)).ToFin(),
                guard<Error>(!fields.IsEmpty, () => new DraftingReason.NoEntries(name)).ToFin(),
                guard<Error>(repeated.IsEmpty, () => new DraftingReason.Repeated(repeated)).ToFin(),
                fields.Map(static (field, index) => guard<Error>(
                    field.MinWidth >= 1 && field.MaxWidth.ForAll(max => max >= field.MinWidth)
                    && field.Characters.Length > 0 && Enum.IsDefined(field.Role)
                    && (field.Role, field.FirstNumber) is (FieldRole.Sequence, >= 0) or (FieldRole.Code or FieldRole.Designator, 0)
                    && !string.IsNullOrWhiteSpace(field.Key) && Enum.IsDefined(field.Obligation),
                    () => new DraftingReason.InvalidField(field, index)).ToFin()).Traverse(static held => held).As())
            .Apply((_, _, _, _) => new NamingStandard(name.Trim(), layout, fields)).As();
    }

    internal int CompareTo(NamingStandard other)
        => ReferenceEquals(this, other) ? 0
        : string.CompareOrdinal(Name, other.Name) is var name and not 0 ? name
        : (Layout.Order, FieldArray.Length).CompareTo((other.Layout.Order, other.FieldArray.Length)) is var shape and not 0 ? shape
        : CompareFields(FieldArray.AsSpan(), other.FieldArray.AsSpan(), 0);

    private static int CompareFields(ReadOnlySpan<NameField> left, ReadOnlySpan<NameField> right, int index)
        => index == left.Length ? 0
        : string.CompareOrdinal(left[index].Key, right[index].Key) is var key and not 0 ? key
        : (left[index].MinWidth, left[index].MaxWidth, left[index].Obligation, left[index].Role, left[index].FirstNumber)
            .CompareTo((right[index].MinWidth, right[index].MaxWidth, right[index].Obligation, right[index].Role, right[index].FirstNumber))
            is var bounds and not 0 ? bounds
        : string.CompareOrdinal(left[index].Characters, right[index].Characters) is var characters and not 0 ? characters
        : CompareFields(left, right, index + 1);
}

public sealed record StandardName : IComparable<StandardName> {

    // --- [FIELDS]

    private readonly Seq<(System.Range Slot, Option<int> Rank)> _parts;
    private readonly int _hashCode;

    private StandardName(NamingStandard standard, string text, Seq<(System.Range Slot, Option<int> Rank)> parts, Option<string> prefix = default) {
        (Standard, Text, _parts) = (standard, text, parts);
        Series = (standard, prefix.IfNone(() => text[..PrefixEnd(parts.AsSpan(), standard.SequenceAt, 0, 0)]));
        Place = standard.SequenceAt < parts.Count ? parts[standard.SequenceAt].Rank.Map(value => (Series, value)) : None;
        _hashCode = HashCode.Combine(standard, StringComparer.Ordinal.GetHashCode(text));
    }

    public NamingStandard Standard { get; }
    public string Text { get; }

    public Seq<(NameField Field, string Value)> Fields => _parts.Choose((index, part) => part.Rank.Map(_ => (Standard.FieldArray[index], Text[part.Slot]))).Strict();

    public Option<string> Find(NameField field) => Standard.FieldArray.AsSpan().IndexOf(field) is >= 0 and var at && _parts[at].Rank.IsSome ? Text[_parts[at].Slot] : None;
    public Option<string> Find(string key) => Standard.FieldIndex(key).Filter(at => _parts[at].Rank.IsSome).Map(at => Text[_parts[at].Slot]);

    public Option<Discipline> Designator => Standard.DesignatorAt.Bind(at => _parts[at].Rank).Map(static rank => Discipline.Items[rank]);
    public Option<int> Sequence => Place.Map(static place => place.Value);

    public Seq<StandardName> Path {
        get {
            (Seq<(NameField Field, string Value)> required, Seq<(NameField Field, string Value)> optional) =
                Fields.Partition(static entry => entry.Field.Obligation is Obligation.Mandatory);
            return optional.Scan(toHashMap(required), static (prefix, entry) => prefix.Add(entry.Field, entry.Value))
                .Choose(fields => Validated(Standard, fields).ToOption()).Strict();
        }
    }

    public Fin<StandardName> WithField(NameField field, Option<string> value)
        => Validated(Standard, value.Match(
            Some: text => toHashMap(Fields).AddOrUpdate(field, text),
            None: () => toHashMap(Fields).Remove(field)));

    public Fin<StandardName> WithSequence(int value)
        => Place.Match<Fin<StandardName>>(
            Some: place => {
                int index = Standard.SequenceAt;
                System.Range slot = _parts[index].Slot;
                NameField field = Standard.FieldArray[index];
                int width = slot.End.Value - slot.Start.Value;
                string digits = value >= 0 ? value.ToString(CultureInfo.InvariantCulture).PadLeft(width, '0') : value.ToString(CultureInfo.InvariantCulture);
                return digits.Length == width && value >= field.FirstNumber && field.Fits(width)
                    && !digits.AsSpan().ContainsAnyExcept(Standard.Allowed[index]) && Standard.Layout.FitsInPlace(digits)
                        ? new StandardName(
                            Standard,
                            string.Concat(Text.AsSpan(..slot.Start), digits, Text.AsSpan(slot.End..)),
                            _parts.Map((part, at) => at == index ? (slot, Some(value)) : part).Strict(),
                            place.Series.Prefix)
                        : Validated(Standard, toHashMap(Fields).SetItem(field, digits));
            },
            None: () => new DraftingReason.NameBroken(Standard, Text));

    [MethodShape]
    public static Fin<StandardName> Validated(NamingStandard standard, HashMap<NameField, string> fields)
        => From(standard, standard.Layout.Compose(standard.Fields, fields)).ToOption().Filter(name => toHashMap(name.Fields) == fields)
            .Match<Fin<StandardName>>(Some: static name => name, None: () => new DraftingReason.Ambiguous(standard, fields));

    public static Fin<StandardName> From(NamingStandard standard, string text)
        => standard.Layout.Parse(standard.FieldArray, standard.Allowed, text)
            .Match<Fin<StandardName>>(Some: parts => new StandardName(standard, text, parts), None: () => new DraftingReason.NameBroken(standard, text));

    public static Option<StandardName> Detect(Seq<NamingStandard> standards, string text)
        => standards.Choose(standard => From(standard, text).ToOption()).Head;

    private static int PrefixEnd(ReadOnlySpan<(System.Range Slot, Option<int> Rank)> parts, int limit, int index, int end)
        => index >= limit || index >= parts.Length ? end : PrefixEnd(parts, limit, index + 1, int.Max(end, parts[index].Slot.End.Value));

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
            .Map(move => entry.Number.WithSequence(move.Next))
            .IfNone(entry.Number).Map(number => (entry.Sheet, Number: number))).Partition();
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

    public bool Equals([NotNullWhen(true)] StandardName? other)
        => other is not null && (ReferenceEquals(this, other)
            || (_hashCode == other._hashCode && string.Equals(Text, other.Text, StringComparison.Ordinal) && Standard.Equals(other.Standard)));

    public override int GetHashCode() => _hashCode;

    public int CompareTo(StandardName? other)
        => other is null ? 1
        : ReferenceEquals(this, other) ? 0
        : Standard.CompareTo(other.Standard) is var standard and not 0 ? standard
        : CompareParts(_parts.AsSpan(), other._parts.AsSpan(), Text.AsSpan(), other.Text.AsSpan(), 0);

    private static int CompareParts(
        ReadOnlySpan<(System.Range Slot, Option<int> Rank)> left, ReadOnlySpan<(System.Range Slot, Option<int> Rank)> right,
        ReadOnlySpan<char> leftText, ReadOnlySpan<char> rightText, int index)
        => index == left.Length ? 0
        : left[index].Rank.CompareTo(right[index].Rank) is var rank and not 0 ? rank
        : leftText[left[index].Slot].SequenceCompareTo(rightText[right[index].Slot]) is var text and not 0 ? text
        : CompareParts(left, right, leftText, rightText, index + 1);

    public static bool operator <(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) < 0;
    public static bool operator <=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) <= 0;
    public static bool operator >(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) > 0;
    public static bool operator >=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) >= 0;

    public override string ToString() => Text;
}
