using System.ComponentModel;
using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using LanguageExt.Traits.Domain;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Number that decides how a procedural material falls on one object. Two objects with one number get one draw")]
[ValueObject<uint>(
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class MaterialSeed : DomainType<MaterialSeed, uint> {
    [Description("Another draw, the same one each time from the same number")]
    public MaterialSeed Next => Drawn(ContentKeys.Of("Next", hash => hash.Integer(_value)));

    public static Fin<MaterialSeed> From(uint value) => TryCreate(value, out MaterialSeed? seed, out Fault<RhinoReason>? fault) ? seed : fault;

    public uint To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref uint value) => validationError = value > 0u ? null : Fault.Of(RhinoReason.OutOfRange, value);

    [Description("Number of an object that states none, from the ids that lead to it")]
    public static MaterialSeed Of(Seq<Guid> path) => Drawn(ContentKeys.Of("MaterialSeed", hash => path.Fold(hash, static (held, id) => held.Id(id))));

    [Description("Number a person types. Digits are the number itself, and any other text stands for one")]
    public static MaterialSeed Named(string text)
        => uint.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out uint number) && number > 0u
            ? Create(number)
            : Drawn(ContentKeys.Of("MaterialSeed", hash => hash.Text(text)));

    private static MaterialSeed Drawn(UInt128 digest) => Create(uint.Max(1u, uint.CreateTruncating(digest)));
}

[Description("A stroke, and the field of the object's design that reads it")]
public sealed record PaintedStroke(string Field, SurfaceStroke Stroke);

[Description("""
    What one object states for itself over the design it shares: the number of its draw, the units a person kept or swapped, the lots it was weighed to, the pieces they drew, and the strokes they painted.
    It lies on the object, or for a piece of a block on the outermost instance, so each instance has its own and a copy takes it along
    """)]
public sealed record MaterialOverrides([property: Description("Number the ids of the object lead to, which decides where none is stated")] MaterialSeed Usual) {
    private static readonly PlacedRecord<MaterialSeed> s_seeds = PlacedRecord.Text(
        "MaterialSeed", static text => Fin.Succ(MaterialSeed.Named(text)), static seed => seed.To().ToString(CultureInfo.InvariantCulture), MaterialSeed.Of);

    private static readonly PlacedRecord<HashMap<Guid, Option<string>>> s_states = PlacedRecord.Of(DictionaryCodec.Json<HashMap<Guid, Option<string>>>("MaterialStates", 1), static _ => HashMap<Guid, Option<string>>());

    private static readonly PlacedRecord<Seq<LayoutChoice>> s_units = PlacedRecord.Of(DictionaryCodec.Json<Seq<LayoutChoice>>("KeptUnits", 1), static _ => Seq<LayoutChoice>());

    private static readonly PlacedRecord<Seq<LayoutLot>> s_lots = PlacedRecord.Of(DictionaryCodec.Json<Seq<LayoutLot>>("WeighedLots", 1), static _ => Seq<LayoutLot>());

    private static readonly PlacedRecord<Seq<Placed<PieceDrawing>>> s_drawings = PlacedRecord.Of(DictionaryCodec.Placed<PieceDrawing>("PieceDrawings", 1), static _ => Seq<Placed<PieceDrawing>>());

    private static readonly PlacedRecord<Seq<PaintedStroke>> s_strokes = PlacedRecord.Of(DictionaryCodec.Json<Seq<PaintedStroke>>("PaintedStrokes", 1) with {
        Transformed = Some<Func<Seq<PaintedStroke>, Transform, Fin<Seq<PaintedStroke>>>>(static (rows, move) => rows
            .Traverse(row => row.Stroke.Transformed(move).Map(stroke => row with { Stroke = stroke })).As().Map(static moved => moved.Strict())),
    }, static _ => Seq<PaintedStroke>());

    [Description("Number a person gave the object. Without one the ids decide")]
    public Option<MaterialSeed> Stated { get; init; }

    [Description("State worn for each shared material, none for the base design. A material absent here follows the shared choice")]
    public HashMap<Guid, Option<string>> States { get; init; }

    [Description("Units that stay as they lie, whatever the number, or lie where another did")]
    public Seq<LayoutChoice> Units { get; init; }

    [Description("Weights its lots are drawn by, so that this wall holds the counts of the mix. None for the mix as it is")]
    public Seq<LayoutLot> Lots { get; init; }

    [Description("Pieces that take the place of the units a design lays, each drawing on the face nearest to its plane, in the model's coordinates and units")]
    public Seq<Placed<PieceDrawing>> Drawings { get; init; }

    [Description("Strokes in the order they were painted, in the model's coordinates and units. What they lay and when is the design's, so one design serves walls with other strokes")]
    public Seq<PaintedStroke> Strokes { get; init; }

    public MaterialSeed Seed => Stated.IfNone(Usual);

    [Description("One number for all of it, to tell whether an object needs forming again")]
    public UInt128 Digest => ContentKeys.Of("MaterialOverrides", hash => hash.Integer(Seed.To())
        .Rows(toSeq(Enumerable.OrderBy(States.AsIterable(), static row => row.Key)), static (rows, row) => rows.Id(row.Key).Optional(row.Value, static (held, name) => held.Text(name)))
        .Rows(Units, static (rows, unit) => Placed(rows, unit.Place).Optional(unit.Drawn, static (draws, drawn) => Placed(draws, drawn.Place).Integer(drawn.Object))
            .Optional(unit.Lot, static (lots, lot) => lots.Integer(lot.Number).Text(Conversions.Unset(lot.Name))))
        .Rows(Lots, static (rows, lot) => rows.Integer(lot.Lot.Number).Text(Conversions.Unset(lot.Lot.Name)).Number(lot.Weight))
        .Rows(Drawings, static (rows, drawing) => Seq(drawing.Origin.X, drawing.Origin.Y, drawing.Origin.Z, drawing.X.X, drawing.X.Y, drawing.X.Z, drawing.Y.X, drawing.Y.Y, drawing.Y.Z)
            .Fold(rows, static (sum, number) => sum.Number(number))
            .Rows(drawing.Value.Pieces, static (pieces, piece) => pieces.Text(piece.Outline.To()).Rows(piece.Words, static (words, word) => words.Text(word))))
        .Rows(Strokes, static (rows, row) => rows.Text(row.Field).Rows(row.Stroke.Points, static (numbers, point) => Seq(
            point.At.X, point.At.Y, point.At.Z, point.Normal.X, point.Normal.Y, point.Normal.Z, point.Width, point.Pressure, point.Corner ? 1d : 0d).Fold(numbers, static (sum, number) => sum.Number(number)))));

    private static XxHash128 Placed(XxHash128 hash, LayoutPlace place) => hash.Integer(place.Along).Integer(place.Course).Integer(place.Leaf).Integer(place.Zone);

    // --- [UNITS]

    [Description("Holds each unit as it lies, whatever number the object gets later. One that is kept already stays as it is")]
    public MaterialOverrides Keep(params Seq<MaterialPiece> units) => units.Fold(this, static (held, unit) => held.With(held.At(unit)));

    [Description("Gives each of two places what the other shows. The same call again gives the wall back")]
    public MaterialOverrides Swap(MaterialPiece first, MaterialPiece second) {
        (LayoutChoice here, LayoutChoice there) = (At(first), At(second));
        return With(there with { Place = first.Place }).With(here with { Place = second.Place });
    }

    [Description("Lets the number of the object decide again at these places")]
    public MaterialOverrides Release(params Seq<LayoutPlace> places) => this with { Units = Units.Filter(row => !places.Exists(place => place == row.Place)).Strict() };

    private LayoutChoice At(MaterialPiece unit)
        => Units.Find(row => row.Place == unit.Place).IfNone(() => new LayoutChoice(unit.Place) { Drawn = Some(new LayoutDraw(unit.Place, Seed.To())), Lot = unit.Lot });

    private MaterialOverrides With(LayoutChoice unit)
        => this with { Units = (Units.Exists(row => row.Place == unit.Place) ? Units.Map(row => row.Place == unit.Place ? unit : row) : Units.Add(unit)).Strict() };

    // --- [STROKES]

    public MaterialOverrides Paint(string field, SurfaceStroke stroke) => this with { Strokes = Strokes.Add(new PaintedStroke(field, stroke)) };

    [Description("Puts what the change answers in place of one stroke: another, several, or none")]
    public MaterialOverrides Repaint(Guid stroke, Func<PaintedStroke, Seq<PaintedStroke>> change)
        => this with { Strokes = Strokes.Bind(row => row.Stroke.Id == stroke ? change(row) : Seq(row)).Strict() };

    [Description("The stroke a place of the model lies on. Where several do, the one painted last")]
    public Option<PaintedStroke> StrokeAt(Point3d place) => Strokes.Rev().Find(row => row.Stroke.Nearest(place).Past <= 0d);

    // --- [FORMING]

    [Description("The state this object wears, following the shared choice when a state has been removed")]
    public Fin<MaterialDesign> In(Guid material, MaterialDesign design)
        => States.Find(material).Match(
            Some: state => state.Match<Fin<MaterialDesign>>(
                Some: name => design.States.Exists(row => string.Equals(row.Name, name, StringComparison.Ordinal)) ? design.In(name) : design,
                None: () => design.Whole()),
            None: () => Fin.Succ(design));

    [Description("What a stone set into a wall takes of it: the draw, the kept units, the lots, and the strokes that come near the stone")]
    internal MaterialOverrides Within(MaterialOverrides wall, BoundingBox stone)
        => this with {
            Stated = Some(wall.Seed),
            States = wall.States + States,
            Units = wall.Units,
            Lots = wall.Lots,
            Strokes = wall.Strokes.Filter(row => row.Stroke.Points.Exists(point => stone.ClosestPoint(point.At).DistanceTo(point.At) <= point.Width)) + Strokes,
        };

    [Description("The wall with the number, the units and the lots of the object, as a design is laid on it")]
    public MaterialInstance On(LayoutWall wall) => MaterialInstance.Of(wall with { Object = Seed.To(), Choices = Units }) with { Lots = Lots };

    [Description("The strokes as a design's fields read them, for MaterialInstance.Strokes. The function takes a place of the model to the meters of the material, its scale included")]
    public HashMap<string, Seq<field_waypoint>> Painted(Func<Point3d, Vector3> place)
        => toHashMap(Strokes.GroupBy(static row => row.Field, static row => row.Stroke).Select(alike => (alike.Key, toSeq(alike)
            .Fold(Seq<field_waypoint>(), (laid, stroke) => laid + Waypoints(stroke, laid.Count, place)).Strict())));

    private static Seq<field_waypoint> Waypoints(SurfaceStroke stroke, int first, Func<Point3d, Vector3> place)
        => (stroke.Points is [var only] ? Seq(only, only) : stroke.Points).Map((point, index) => {
            Vector3 at = place(point.At);
            Vector3 outward = place(point.At + point.Width / 2d * (point.Normal.IsZero ? Vector3d.ZAxis : point.Normal)) - at;
            return new field_waypoint {
                position = at, width = outward.Length(), facing = point.Normal.IsZero ? Vector3.Zero : Vector3.Normalize(outward), pressure = (float)point.Pressure,
                from = index is 0 ? ShadingTypes.field_none : (uint)(first + index - 1), smoothness = point.Corner ? 0f : 1f,
            };
        });

    // --- [DOCUMENTS]

    private Option<HashMap<Guid, Option<string>>> Chosen => Conversions.Present(!States.IsEmpty, States);

    private Option<Seq<LayoutChoice>> Held => Conversions.Present(!Units.IsEmpty, Units);

    private Option<Seq<LayoutLot>> Weighed => Conversions.Present(!Lots.IsEmpty, Lots);

    private Option<Seq<Placed<PieceDrawing>>> Drawn => Conversions.Present(!Drawings.IsEmpty, Drawings);

    private Option<Seq<PaintedStroke>> Marked => Conversions.Present(!Strokes.IsEmpty, Strokes);

    [Description("Gives them to an object as it is added, or to a member of a block before its definition is")]
    public Seq<Step<ObjectAttributes>> Attributes => [s_seeds.Store("", Stated), s_states.Store("", Chosen), s_units.Store("", Held), s_lots.Store("", Weighed), s_drawings.Store("", Drawn), s_strokes.Store("", Marked)];

    [Description("What each piece states, once however many of its faces are named")]
    public static IO<Seq<(PlacedObject Placed, MaterialOverrides Overrides)>> Read(Seq<PlacedObject> pieces) {
        Seq<PlacedObject> placed = toSeq(pieces.DistinctBy(static piece => piece.Path)).Strict();
        return from seeds in s_seeds.Read(placed)
               from states in s_states.Read(placed)
               from units in s_units.Read(placed)
               from lots in s_lots.Read(placed)
               from drawings in s_drawings.Read(placed)
               from strokes in s_strokes.Read(placed)
               select placed.Map((piece, index) => (piece, Overrides: new MaterialOverrides(seeds[index].Usual) {
                   Stated = seeds[index].Kept, States = states[index].Value, Units = units[index].Value, Lots = lots[index].Value, Drawings = drawings[index].Value, Strokes = strokes[index].Value,
               })).Strict();
    }

    [Description("Keeps what the change answers for each piece, in one undo step. An object that states nothing any more holds nothing. Objects their mode or layer locks are left out of the answer")]
    public static IO<Seq<(PlacedObject Placed, MaterialOverrides Overrides)>> Edit(
        RhinoDoc doc, Seq<PlacedObject> pieces, Func<PlacedObject, MaterialOverrides, MaterialOverrides> change, Option<ObjectModes> modes = default) {
        return Read(pieces).Map(rows => rows.Map(row => (row.Placed, Held: row.Overrides, Next: change(row.Placed, row.Overrides))).Strict()).Bind(rows => Commits.Write(doc,
            from seeds in Written(rows, s_seeds, static row => row.Stated)
            from states in Written(rows, s_states, static row => row.Chosen)
            from units in Written(rows, s_units, static row => row.Held)
            from lots in Written(rows, s_lots, static row => row.Weighed)
            from drawings in Written(rows, s_drawings, static row => row.Drawn)
            from strokes in Written(rows, s_strokes, static row => row.Marked)
            let refused = toHashSet(seeds + states + units + lots + drawings + strokes)
            select rows.Filter(row => !refused.Contains(row.Placed.Path)).Map(static row => (row.Placed, Overrides: row.Next)).Strict()));

        IO<Seq<Seq<Guid>>> Written<T>(Seq<(PlacedObject Placed, MaterialOverrides Held, MaterialOverrides Next)> rows, PlacedRecord<T> record, Func<MaterialOverrides, Option<T>> part) {
            FrozenDictionary<Seq<Guid>, Option<T>> changed = rows.Filter(row => part(row.Held) != part(row.Next)).ToFrozenDictionary(static row => row.Placed.Path, row => part(row.Next));
            return changed.Count is 0 ? IO.pure(Seq<Seq<Guid>>())
                : record.Edit(doc, rows.Map(static row => row.Placed).Filter(placed => changed.ContainsKey(placed.Path)).Strict(), row => changed[row.Placed.Path], modes)
                    .Map(done => toSeq(changed.Keys.Except(done.Map(static row => row.Placed.Path))).Strict());
        }
    }

    [Description("Takes every kept unit away, as a place names another unit once the bond changes. Locked and hidden objects lose theirs too. Answers how many went")]
    public static IO<int> ReleaseAll(RhinoDoc doc, Seq<PlacedObject> pieces) => s_units.Remove(doc, pieces, Some(ObjectModes.Ignored)).Map(static gone => gone.Sum(static held => held.Value.Count));

    [Description("Explodes blocks and gives each piece what its instance stated for it, which Rhino's own Explode drops")]
    public static IO<Seq<Guid>> Explode(RhinoDoc doc, ObjectTarget instances, bool nested = false, Func<PlacedObject, bool>? filter = null, bool deleteInstances = true)
        => from seeds in s_seeds.Carried(doc, instances)
           from states in s_states.Carried(doc, instances)
           from units in s_units.Carried(doc, instances)
           from lots in s_lots.Carried(doc, instances)
           from drawings in s_drawings.Carried(doc, instances)
           from strokes in s_strokes.Carried(doc, instances)
           from made in Instances.Explode(doc, instances, nested, filter, deleteInstances, piece => seeds(piece) + states(piece) + units(piece) + lots(piece) + drawings(piece) + strokes(piece))
           select made;
}
