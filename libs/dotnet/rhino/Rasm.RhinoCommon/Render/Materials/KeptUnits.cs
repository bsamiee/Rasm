using System.ComponentModel;
using System.Globalization;
using LanguageExt.Traits.Domain;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Digests;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Number that decides how a procedural material falls on one object. Two objects with one number get one draw")]
[ValueObject<uint>(
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class MaterialSeed : DomainType<MaterialSeed, uint> {
    [Description("Where an object keeps its number, for pieces a caller already holds")]
    public static PlacedRecord<MaterialSeed> Record { get; } = PlacedRecord.Text(
        nameof(MaterialSeed), static text => Fin.Succ(Named(text)), static seed => seed._value.ToString(CultureInfo.InvariantCulture), Of);

    [Description("Another draw, the same one each time from the same number")]
    public MaterialSeed Next => Drawn(ContentKeys.Of(nameof(Next), hash => hash.Integer(_value)));

    // --- [CONSTRUCTION]

    public static Fin<MaterialSeed> From(uint value) => TryCreate(value, out MaterialSeed? seed, out Fault<RhinoReason>? fault) ? seed : fault;

    public uint To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref uint value) => validationError = value > 0u ? null : Fault.Of(RhinoReason.OutOfRange, value);

    [Description("Number of an object that keeps none, from the ids that lead to it")]
    public static MaterialSeed Of(Seq<Guid> path) => Drawn(ContentKeys.Of(nameof(MaterialSeed), hash => path.Fold(hash, static (held, id) => held.Id(id))));

    [Description("Number a person types. Digits are the number itself, and any other text stands for one")]
    public static MaterialSeed Named(string text)
        => uint.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out uint number) && number > 0u
            ? Create(number)
            : Drawn(ContentKeys.Of(nameof(MaterialSeed), hash => hash.Text(text)));

    private static MaterialSeed Drawn(UInt128 digest) => Create(uint.Max(1u, uint.CreateTruncating(digest)));

    // --- [DOCUMENTS]

    [Description("Number of each surface a target reaches, in the order of its Reached")]
    public static IO<Seq<PlacedValue<MaterialSeed>>> Read(RhinoDoc doc, MaterialTarget target)
        => target.Reached(doc).Bind(static reached => Record.Read(reached.Map(static row => row.Placed).Strict()));

    [Description("Keeps the number the change answers for the one an object has. None clears it, and the ids decide again")]
    public static IO<Seq<PlacedValue<MaterialSeed>>> Edit(RhinoDoc doc, MaterialTarget target, Func<MaterialSeed, Option<MaterialSeed>> change, Option<ObjectModes> modes = default)
        => target.Reached(doc).Bind(reached => Record.Edit(doc, reached.Map(static row => row.Placed).Strict(), held => Fin.Succ(change(held.Value)), modes));
}

[Description("What lies at a place of a wall: the draw of the unit at Drawn, made for Seed. The draw decides the lot where none is named")]
public sealed record KeptUnit(LayoutPlace Place, LayoutPlace Drawn, MaterialSeed Seed, Option<LayoutEntry> Lot);

[Description("Units a person kept or swapped on one object, beside the number that decides the rest")]
public sealed record KeptUnits(MaterialSeed Seed, Seq<KeptUnit> Rows) {
    [Description("Where an object keeps its units, for pieces a caller already holds")]
    public static PlacedRecord<Seq<KeptUnit>> Record { get; } = PlacedRecord.Of(DictionaryCodec.Json<Seq<KeptUnit>>(nameof(KeptUnits), 1), static _ => Seq<KeptUnit>());

    // --- [CHOICES]

    [Description("Holds each unit as it lies, whatever number the object gets later. One that is kept already stays as it is")]
    public KeptUnits Keep(params Seq<MaterialPiece> units) => units.Fold(this, static (held, unit) => held.With(held.At(unit)));

    [Description("Gives each of two places what the other shows. The same call again gives the wall back")]
    public KeptUnits Swap(MaterialPiece first, MaterialPiece second) {
        (KeptUnit here, KeptUnit there) = (At(first), At(second));
        return With(there with { Place = first.Place }).With(here with { Place = second.Place });
    }

    [Description("Lets the number of the object decide again at these places")]
    public KeptUnits Release(params Seq<LayoutPlace> places) => this with { Rows = Rows.Filter(row => !places.Exists(place => place == row.Place)).Strict() };

    private KeptUnit At(MaterialPiece unit) => Rows.Find(row => row.Place == unit.Place).IfNone(() => new KeptUnit(unit.Place, unit.Place, Seed, unit.Lot));

    private KeptUnits With(KeptUnit unit)
        => this with { Rows = (Rows.Exists(row => row.Place == unit.Place) ? Rows.Map(row => row.Place == unit.Place ? unit : row) : Rows.Add(unit)).Strict() };

    // --- [FORMING]

    [Description("The wall with the number and the units of the object, as the layout of a design takes them")]
    public LayoutWall On(LayoutWall wall)
        => wall with {
            Object = Seed.To(),
            Choices = Rows.Map(static row => new LayoutChoice(row.Place) { Taken = Some(row.Drawn), Object = row.Seed.To(), Lot = row.Lot }).Strict(),
        };

    // --- [DOCUMENTS]

    [Description("Number and kept units of each surface a target reaches, in the order of its Reached")]
    public static IO<Seq<(PlacedObject Placed, KeptUnits Units)>> Read(RhinoDoc doc, MaterialTarget target)
        => from placed in target.Reached(doc).Map(static reached => reached.Map(static row => row.Placed).Strict())
           from seeds in MaterialSeed.Record.Read(placed)
           from rows in Record.Read(placed)
           select seeds.Zip(rows, static (seed, kept) => (seed.Placed, Units: new KeptUnits(seed.Value, kept.Value))).Strict();

    public static IO<Seq<(PlacedObject Placed, KeptUnits Units)>> Edit(RhinoDoc doc, MaterialTarget target, Func<KeptUnits, KeptUnits> change, Option<ObjectModes> modes = default)
        => from held in Read(doc, target)
           let units = held.DistinctBy(static row => row.Placed.Path).ToFrozenDictionary(static row => row.Placed.Path, static row => row.Units)
           from edited in Record.Edit(doc, held.Map(static row => row.Placed).Strict(), row => change(units[row.Placed.Path]).Rows switch {
               [] => Option<Seq<KeptUnit>>.None,
               var rows => Some(rows),
           }, modes)
           select edited.Map(row => (row.Placed, Units: units[row.Placed.Path] with { Rows = row.Value })).Strict();

    [Description("Takes every kept unit away, as a place names another unit once the bond changes. Locked and hidden objects lose theirs too. Answers how many went")]
    public static IO<int> Clear(RhinoDoc doc, MaterialTarget target)
        => from reached in target.Reached(doc)
           from gone in Record.Remove(doc, reached.Map(static row => row.Placed).Strict(), Some(ObjectModes.Ignored))
           select gone.Sum(static held => held.Value.Count);

    [Description("Explodes blocks and gives each piece the number, the units and the painted strokes its instance kept for it, which Rhino's own Explode drops")]
    public static IO<Seq<Guid>> Explode(RhinoDoc doc, ObjectTarget instances, bool nested = false, Option<PieceVisibility> visibility = default, bool deleteInstances = true)
        => from seeds in MaterialSeed.Record.Carried(doc, instances)
           from rows in Record.Carried(doc, instances)
           from strokes in PaintedStrokes.Record.Carried(doc, instances)
           from made in Instances.Explode(doc, instances, nested, visibility, deleteInstances, piece => seeds(piece) + rows(piece) + strokes(piece))
           select made;
}
