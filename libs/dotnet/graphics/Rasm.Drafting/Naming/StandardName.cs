using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using SuperLinq;

namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StandardName : IComparable<StandardName> {
    private readonly Seq<(System.Range Slot, Option<int> Rank)> _parts;
    private readonly int _hashCode;

    public NamingStandard Standard { get; }
    public string Text { get; }
    private (NamingStandard Standard, string Prefix) Series { get; }
    private Option<((NamingStandard Standard, string Prefix) Series, int Value)> Place { get; }

    private StandardName(NamingStandard standard, string text, Seq<(System.Range Slot, Option<int> Rank)> parts, Option<string> prefix = default) {
        (Standard, Text, _parts) = (standard, text, parts);
        Series = (standard, prefix.IfNone(() => text[..parts.Take(standard.SequenceAt).Map(static part => part.Slot.End.Value).Max(0)]));
        Place = parts.At(standard.SequenceAt).Bind(static part => part.Rank).Map(value => (Series, value));
        _hashCode = HashCode.Combine(standard, StringComparer.Ordinal.GetHashCode(text));
    }

    public Seq<(NameField Field, string Value)> Fields => _parts.Choose((index, part) => part.Rank.Map(_ => (Standard.Fields[index], Text[part.Slot]))).Strict();
    public Option<int> Sequence => Place.Map(static place => place.Value);

    public Seq<StandardName> Path {
        get {
            (Seq<(NameField Field, string Value)> required, Seq<(NameField Field, string Value)> optional) =
                Fields.Partition(static entry => entry.Field.Required);
            return optional.Scan(Keyed(required), static (prefix, entry) => prefix.Add(entry.Field.Key, entry.Value))
                .Choose(fields => Validated(Standard, fields).ToOption()).Strict();
        }
    }

    [MethodShape]
    public static Fin<StandardName> Validated(NamingStandard standard, HashMap<string, string> fields)
        => toSeq(fields.Keys).Traverse(key => Fault.Unless(standard.Indices.ContainsKey(key), DraftingReason.Undeclared, key)).As()
            .Bind(_ => From(standard, standard.Layout.Compose(standard.Fields, fields)))
            .Bind(name => Fault.Unless(Keyed(name.Fields) == fields, DraftingReason.Ambiguous, name.Text).Map(_ => name));

    public static Fin<StandardName> From(NamingStandard standard, string text)
        => Parsed(standard, text).Match<Fin<StandardName>>(
            Some: static name => name,
            None: () => Error.Many(standard.Layout.Refusals(standard, text).Map<Error>(refusal => refusal.In(text))));

    public static Option<StandardName> Detect(Seq<NamingStandard> standards, string text)
        => standards.Choose(standard => Parsed(standard, text)).Head;

    private static Option<StandardName> Parsed(NamingStandard standard, string text)
        => standard.Layout.Parse(standard, text).Map(parts => new StandardName(standard, text, parts));

    private static HashMap<string, string> Keyed(Seq<(NameField Field, string Value)> fields) => toHashMap(fields.Map(static entry => (entry.Field.Key, entry.Value)));

    // --- [NAME_FIELDS]

    public Option<string> Find(string key) => Standard.Indices.Find(key).Filter(at => _parts[at].Rank.IsSome).Map(at => Text[_parts[at].Slot]);

    public Option<string> Meaning(string key)
        => Standard.Indices.Find(key).Bind(at => _parts[at].Rank.Bind(rank => Standard.Fields[at].Codes.At(rank))).Map(static row => row.Meaning);

    public Fin<StandardName> WithField(string key, Option<string> value) {
        HashMap<string, string> fields = Keyed(Fields);
        return Validated(Standard, value.Match(Some: text => fields.AddOrUpdate(key, text), None: () => fields.Remove(key)));
    }

    public Fin<StandardName> WithSequence(int value)
        => Place.Match(
            Some: place => {
                int index = Standard.SequenceAt;
                System.Range slot = _parts[index].Slot;
                int width = slot.End.Value - slot.Start.Value;
                string digits = value.ToString(CultureInfo.InvariantCulture).PadLeft(width, '0');
                return digits.Length == width && Standard.Classify(index, digits).Rank.IsSome && Standard.Layout.CanReplace(digits, Standard.UnambiguousSequencePrefix)
                        ? new StandardName(
                            Standard,
                            string.Concat(Text.AsSpan(..slot.Start), digits, Text.AsSpan(slot.End..)),
                            _parts.Map((part, at) => at == index ? (slot, Some(value)) : part).Strict(),
                            place.Series.Prefix)
                        : WithField(Standard.Fields[index].Key, digits);
            },
            None: () => Fault.Of(DraftingReason.Missing, Text));

    // --- [SERIES]

    public static Fin<Seq<(TSheet Sheet, StandardName Number)>> Renumber<TSheet>(Seq<(TSheet Sheet, StandardName Number)> ordered, Seq<StandardName> others) {
        Dictionary<((NamingStandard Standard, string Prefix) Series, int Value), int> places = ordered.Choose(static entry => entry.Number.Place).Distinct()
            .GroupBy(static place => place.Series)
            .SelectMany(static series => {
                int least = series.Min(static place => place.Value);
                return series.Select((place, index) => (place, least + index));
            })
            .ToDictionary();
        return ordered.Traverse(entry => entry.Number.Place
            .Map(place => (place.Value, Next: places[place])).Filter(static move => move.Next != move.Value)
            .Map(move => entry.Number.WithSequence(move.Next)).IfNone(entry.Number).Map(number => (entry.Sheet, Number: number))).As().Bind(renumbered => {
                FrozenSet<StandardName> taken = renumbered.Map(static entry => entry.Number).Concat(in others).Duplicates().ToFrozenSet();
                return renumbered.Map((entry, index) => Fault.Unless(!taken.Contains(entry.Number), DraftingReason.Taken, entry.Number, index)).Traverse(identity).As().Map(_ => renumbered);
            });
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
        : _parts.AsSpan().SequenceCompareTo(other._parts.AsSpan(), Comparer<(System.Range Slot, Option<int> Rank)>.Create((left, right) =>
            left.Rank.CompareTo(right.Rank) is var rank and not 0 ? rank : Text.AsSpan(left.Slot).SequenceCompareTo(other.Text.AsSpan(right.Slot))));

    public static bool operator <(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) < 0;
    public static bool operator <=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) <= 0;
    public static bool operator >(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) > 0;
    public static bool operator >=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) >= 0;

    public override string ToString() => Text;
}
