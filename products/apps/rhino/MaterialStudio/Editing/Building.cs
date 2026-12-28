using Rasm.Editing.Fields;
using Rasm.Materials;
using Rasm.Materials.Surroundings;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Styling;
using Rhino;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallMeasure(material_property Property, int Lane = 0) {
    internal static Seq<WallMeasure> All { get; } = [
        new(material_property.visibility), new(material_property.rain), new(material_property.flow, Lane: 1), new(material_property.splash),
        new(material_property.contact_height), new(material_property.facing, Lane: 2), new(material_property.edge_distance),
        new(material_property.corner_distance), new(material_property.contact),
    ];
}

internal sealed record BuildingReading(Seq<MeasuredObject> Walls, HashMap<WallMeasure, AreaDistribution> Spreads) {
    internal static BuildingReading Empty { get; } = new([], []);

    public bool IsMeasuring { get; init; }
    public Option<Error> Refusal { get; init; }

    internal static BuildingReading Of(Seq<MeasuredObject> walls)
        => new(walls, toHashMap(WallMeasure.All.Choose(measure => walls
            .Traverse(wall => wall.Surface.Plane(measure.Property).Map(plane => (wall.Surface, Plane: plane))).As()
            .Bind(rows => AreaDistribution.Of(rows, measure.Lane).ToOption()).Map(spread => (measure, spread)))));

    internal bool Covers(Seq<ReachedSurface> reached)
        => Walls.Map(static wall => (wall.Path, wall.Faces)) == reached.Map(static row => (row.Placed.Path, row.Faces));
}

internal sealed class Building {
    private const double Texels = 1_024d;
    private const double Finest = 1d / 256d;

    private readonly RhinoDoc _document;
    private readonly Atom<Seq<SurfaceTarget>> _asked = Atom(Seq<SurfaceTarget>());
    private readonly Ref<BuildingReading> _reading = Ref(BuildingReading.Empty);
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _work = Ref(Option<Owned<ForkIO<Unit>>>.None);

    private Building(RhinoDoc document) => _document = document;

    private static Building Of(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(Building), _ => new Building(doc));

    internal static IO<BuildingReading> Read(RhinoDoc doc) => Of(doc)._reading.ValueIO;

    internal static HostEvent<Unit> Changed(RhinoDoc doc) => HostEvent.Of(Of(doc)._reading).Signal();

    internal static IO<Unit> Ask(RhinoDoc doc, Seq<SurfaceTarget> walls)
        => Of(doc)._asked.SwapMaybeIO(held => Conversions.Present(held != walls, walls)).Map(unit);

    internal static IO<Unit> Follow(RhinoDoc doc)
        => from scope in IO.env
           let building = Of(doc)
           let measured = building.Restarted.Scoped(Some(scope))
           from asked in HostEvent.Of(building._asked).Within(_ => measured)
           from moved in DocumentEvents.ModelChanged(doc).PerTurn().Within(_ => when(!building._asked.Value.IsEmpty, measured).As())
           from released in Scopes.Released(building.Ended)
           select unit;

    // --- [MEASURING]

    private IO<Unit> Ended => Scopes.Clear(_work) >> Settled(BuildingReading.Empty);

    private IO<Unit> Restarted
        => _asked.ValueIO.Bind(walls => walls.IsEmpty ? Ended
            : Scopes.Clear(_work) >> Scopes.Replace(_work, Scopes.Forked(+(Measured(walls).OnMainThread | @catch(static error => !error.Is(Errors.Cancelled),
                error => Told(held => held with { IsMeasuring = false, Refusal = Some(error) }))))).Map(unit));

    private IO<Unit> Measured(Seq<SurfaceTarget> walls)
        => from reached in new MaterialTarget.Surfaces(walls).Reached(_document)
           from texel in IO.lift(() => Texel(reached))
           let measurement = new SurfaceMeasurement(UnitsNet.Length.FromMeters(texel), new SurfaceMeasures(WallMeasure.All.Map(static measure => measure.Property)))
           from held in _reading.ValueIO
           from stale in measurement.Stale(_document, held.Walls)
           from settled in stale.IsEmpty && held.Covers(reached) ? Told(static now => now with { IsMeasuring = false, Refusal = None }) : Replaced(measurement, reached)
           select settled;

    private double Texel(Seq<ReachedSurface> reached)
        => double.Max(Finest, double.Exp2(double.Ceiling(double.Log2(Quantities.From(
            reached.Map(static row => row.Placed.Object.Geometry.GetBoundingBox(row.Placed.Placement).Diagonal.MaximumCoordinate).Max(0d), _document.ModelUnits).Meters.ToDouble() / Texels))));

    private IO<Unit> Replaced(SurfaceMeasurement measurement, Seq<ReachedSurface> reached)
        => (from earlier in _reading.Exchange(static held => held with { IsMeasuring = true, Refusal = None })
            from made in Scopes.Acquired(measurement.Measure(_document, reached, earlier.Walls), fresh => Released(fresh, earlier.Walls))
            from read in MaterialBake.InBackground(IO.lift(() => BuildingReading.Of(made)))
            from settled in Settled(read)
            select settled).BracketFail();

    private IO<Unit> Told(Func<BuildingReading, BuildingReading> change) => _reading.Exchange(change).Map(static _ => unit);

    private IO<Unit> Settled(BuildingReading next) => _reading.Exchange(_ => next).Bind(prior => Released(prior.Walls, next.Walls));

    private static IO<Unit> Released(Seq<MeasuredObject> walls, Seq<MeasuredObject> kept)
        => IO.lift(() => Calls.Disposed(walls.Filter(wall => !kept.Exists(held => ReferenceEquals(held.Mesh, wall.Mesh)))));

    // --- [CONTROLS]

    internal static Group<StudioState> Guide { get; } = new(
        Row.Of(static (StudioState state) => state.Bench.Guided) with {
            Name = "Guided by this building",
            Help = "Measure shelter, rain, edges and ground on the selected walls, for any control to follow.",
        },
        Row.Show<StudioState>("Measured", static state => new View.Text(state.Measured switch {
            { Refusal: { IsSome: true } refusal } => refusal.Map(static error => error.Message).IfNone(""),
            { IsMeasuring: true, Walls.IsEmpty: true } => "Measuring the selected walls.",
            { IsMeasuring: true } => "Building changed. Measuring again.",
            _ => "Select the walls to measure.",
        }) { Role = TypeRole.Note }) with {
            Shown = static state => state.Bench.Guided && (state.Measured.Refusal.IsSome || state.Measured.IsMeasuring || state.Measured.Walls.IsEmpty),
        }) {
        Name = "This building",
        Shown = static state => state.Finish.IsSome,
    };
}
