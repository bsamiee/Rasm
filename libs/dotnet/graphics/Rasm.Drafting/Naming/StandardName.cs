using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;

namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SheetType {
    public static readonly SheetType General = new(0, "General");
    public static readonly SheetType Plans = new(1, "Plans");
    public static readonly SheetType Elevations = new(2, "Elevations");
    public static readonly SheetType Sections = new(3, "Sections");
    public static readonly SheetType LargeScaleViews = new(4, "Large-Scale Views");
    public static readonly SheetType Details = new(5, "Details");
    public static readonly SheetType SchedulesAndDiagrams = new(6, "Schedules and Diagrams");
    public static readonly SheetType UserDefined = new(7, "User Defined");
    public static readonly SheetType FurtherUserDefined = new(8, "User Defined");
    public static readonly SheetType Representations = new(9, "3D Representations");

    public string Name { get; }

    public static Clause Source { get; } = Publication.Ncs.At("UDS 1.3, Sheet Type Designators");
}

[SmartEnum<string>(
    SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None,
    EqualityComparisonOperators = OperatorsGeneration.None, ComparisonOperators = OperatorsGeneration.None, SkipIComparable = true)]
[ValidationError<Fault<DraftingReason>>]
public sealed partial class Discipline {
    public static readonly Discipline General = new("G", "General");
    public static readonly Discipline HazardousMaterials = new("H", "Hazardous Materials");
    public static readonly Discipline Survey = new("V", "Survey/Mapping");
    public static readonly Discipline Geotechnical = new("B", "Geotechnical");
    public static readonly Discipline Civil = new("C", "Civil");
    public static readonly Discipline Landscape = new("L", "Landscape");
    public static readonly Discipline Structural = new("S", "Structural");
    public static readonly Discipline Architectural = new("A", "Architectural");
    public static readonly Discipline Interiors = new("I", "Interiors");
    public static readonly Discipline Equipment = new("Q", "Equipment");
    public static readonly Discipline FireProtection = new("F", "Fire Protection");
    public static readonly Discipline Plumbing = new("P", "Plumbing");
    public static readonly Discipline Process = new("D", "Process");
    public static readonly Discipline Mechanical = new("M", "Mechanical");
    public static readonly Discipline Electrical = new("E", "Electrical");
    public static readonly Discipline DistributedEnergy = new("W", "Distributed Energy");
    public static readonly Discipline Telecommunications = new("T", "Telecommunications");
    public static readonly Discipline Resource = new("R", "Resource");
    public static readonly Discipline OtherDisciplines = new("X", "Other Disciplines");
    public static readonly Discipline Contractor = new("Z", "Contractor/Shop Drawings");
    public static readonly Discipline Operations = new("O", "Operations");

    public string Name { get; }

    public static Clause Source { get; } = Publication.Ncs.At("UDS 1.3, Level 1 Discipline Designators");
}

public sealed record StandardName : IComparable<StandardName> {
    private readonly Seq<(System.Range Slot, Option<int> Rank)> _parts;
    private readonly int _hashCode;

    private StandardName(NamingStandard standard, string text, Seq<(System.Range Slot, Option<int> Rank)> parts, Option<string> prefix = default) {
        (Standard, Text, _parts) = (standard, text, parts);
        Series = (standard, prefix.IfNone(() => text[..parts.Take(standard.SequenceAt).Fold(0, static (end, part) => int.Max(end, part.Slot.End.Value))]));
        Place = standard.SequenceAt < parts.Count ? parts[standard.SequenceAt].Rank.Map(value => (Series, value)) : None;
        _hashCode = HashCode.Combine(standard, StringComparer.Ordinal.GetHashCode(text));
    }

    public NamingStandard Standard { get; }
    public string Text { get; }

    public Seq<(NameField Field, string Value)> Fields => _parts.Choose((index, part) => part.Rank.Map(_ => (Standard.Fields[index], Text[part.Slot]))).Strict();

    public Option<string> Find(string key) => Standard.FieldIndex(key).Filter(at => _parts[at].Rank.IsSome).Map(at => Text[_parts[at].Slot]);

    public Option<Discipline> Designator => Standard.DesignatorAt.Bind(at => _parts[at].Rank).Map(static rank => Discipline.Items[rank]);
    public Option<int> Sequence => Place.Map(static place => place.Value);

    public Seq<StandardName> Path {
        get {
            (Seq<(NameField Field, string Value)> required, Seq<(NameField Field, string Value)> optional) =
                Fields.Partition(static entry => entry.Field.Required);
            return optional.Scan(Keyed(required), static (prefix, entry) => prefix.Add(entry.Field.Key, entry.Value))
                .Choose(fields => Validated(Standard, fields).ToOption()).Strict();
        }
    }

    private static HashMap<string, string> Keyed(Seq<(NameField Field, string Value)> fields) => toHashMap(fields.Map(static entry => (entry.Field.Key, entry.Value)));

    // --- [FIELDS]

    public Fin<StandardName> WithField(string key, Option<string> value)
        => Validated(Standard, value.Match(Some: text => Keyed(Fields).AddOrUpdate(key, text), None: () => Keyed(Fields).Remove(key)));

    public Fin<StandardName> WithSequence(int value)
        => Place.Match(
            Some: place => {
                int index = Standard.SequenceAt;
                System.Range slot = _parts[index].Slot;
                NameField field = Standard.Fields[index];
                int width = slot.End.Value - slot.Start.Value;
                string digits = value.ToString(CultureInfo.InvariantCulture).PadLeft(width, '0');
                return digits.Length == width && Standard.Rank(index, digits).IsSome && Standard.Layout.CanReplace(digits, Standard.UnambiguousSequencePrefix)
                        ? new StandardName(
                            Standard,
                            string.Concat(Text.AsSpan(..slot.Start), digits, Text.AsSpan(slot.End..)),
                            _parts.Map((part, at) => at == index ? (slot, Some(value)) : part).Strict(),
                            place.Series.Prefix)
                        : Validated(Standard, Keyed(Fields).SetItem(field.Key, digits));
            },
            None: () => Fault.Of(DraftingReason.Missing, Text));

    [MethodShape]
    public static Fin<StandardName> Validated(NamingStandard standard, HashMap<string, string> fields)
        => toSeq(fields.Keys).Traverse(key => Fault.Unless(standard.FieldIndex(key).IsSome, DraftingReason.Undeclared, key)).As()
            .Bind(_ => From(standard, standard.Layout.Compose(standard.Fields, fields)))
            .Bind(name => Fault.Unless(Keyed(name.Fields) == fields, DraftingReason.Ambiguous, name.Text).Map(_ => name));

    public static Fin<StandardName> From(NamingStandard standard, string text)
        => standard.Layout.Parse(standard, text).Match<Fin<StandardName>>(
            Some: parts => new StandardName(standard, text, parts),
            None: () => Error.Many(standard.Layout.Refusals(standard.Fields, text).Map<Error>(refusal => refusal.In(text))));

    public static Option<StandardName> Detect(Seq<NamingStandard> standards, string text)
        => standards.Choose(standard => From(standard, text).ToOption()).Head;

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
            ? renumbered.Choose((index, entry) => taken[entry.Number] is 1 ? None : Some<Error>(Fault.Of(DraftingReason.Taken, entry.Number, index))) switch {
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
        : _parts.Zip(other._parts, (left, right) => left.Rank.CompareTo(right.Rank) is var rank and not 0
            ? rank : Text.AsSpan(left.Slot).SequenceCompareTo(other.Text.AsSpan(right.Slot))).FirstOrDefault(static order => order is not 0);

    public static bool operator <(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) < 0;
    public static bool operator <=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) <= 0;
    public static bool operator >(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) > 0;
    public static bool operator >=(StandardName? left, StandardName? right) => Comparer<StandardName>.Default.Compare(left, right) >= 0;

    public override string ToString() => Text;
}
