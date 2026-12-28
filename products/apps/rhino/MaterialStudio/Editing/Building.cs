using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Meshes;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using UnitsNet.Units;
using Wacton.Unicolour.Datasets;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallMeasure(material_property Property, string Name, Scale Scale, string Help) {
    private static readonly Scale s_share = Scale.Of(RatioUnit.Percent, 1d).Above(0d);

    internal static Seq<WallMeasure> All { get; } = [
        new(material_property.visibility, "Open sky", Scale.Percent, "How much of the sky each place sees. Sheltered places are low."),
        new(material_property.rain, "Driving rain", s_share, "Rain that reaches the wall, against rain on open ground."),
        new(material_property.flow, "Water running down", Scale.Length, "Length of wall above whose rain passes here.") { Lane = 1 },
        new(material_property.splash, "Splash from the ground", s_share, "Rain thrown back up from the ground or a ledge."),
        new(material_property.contact_height, "Height above the ground", Scale.Length, "Height over the line where the wall meets what it stands on."),
        new(material_property.facing, "Facing up or down", Scale.Free.Within(-1d, 1d), "1 on a sill that looks at the sky, 0 on a wall, -1 on a soffit.") { Lane = 2 },
        new(material_property.edge_distance, "Outside edges", Scale.Length.Below(0d), "Distance to the nearest arris, counted down from 0 at the edge."),
        new(material_property.corner_distance, "Inside corners", Scale.Length.Above(0d), "Distance to the nearest inside corner."),
        new(material_property.contact, "Gap to the next piece", Scale.Length.Above(0d), "Way through the air to the nearest other piece."),
    ];

    public int Lane { get; init; }
}

internal sealed record BuildingReading(Seq<MeasuredObject> Walls, HashMap<WallMeasure, AreaDistribution> Spreads) {
    internal static BuildingReading Empty { get; } = new([], []);

    public bool IsMeasuring { get; init; }
    public Option<Error> Refusal { get; init; }
    public Option<ColorScale> Colors { get; init; }

    internal static BuildingReading Of(Seq<MeasuredObject> walls)
        => new(walls, toHashMap(WallMeasure.All.Choose(measure => walls
            .Traverse(wall => wall.Surface.Plane(measure.Property).Map(plane => (wall.Surface, Plane: plane))).As()
            .Bind(rows => AreaDistribution.Of(rows, measure.Lane).ToOption()).Map(spread => (measure, spread)))));

    internal Option<IDistribution> Behind(MaterialDesign design, string field, field_lane lane)
        => from step in design.Step(field)
           from reading in step.Record<material_reading>()
           from measure in WallMeasure.All.Find(measure => measure.Property == reading.property && measure.Lane == (int)lane)
           from spread in Spreads.Find(measure)
           select (IDistribution)spread;

    internal bool Covers(Seq<ReachedSurface> reached)
        => Walls.Map(static wall => (wall.Path, wall.Faces)) == reached.Map(static row => (row.Placed.Path, row.Faces));
}

internal sealed class Building {
    private const double Finest = 1d / 256d;
    private const double Extremes = 0.02;

    internal static ObjectForming Forming { get; } = new(new SurfaceMeasurement(
        UnitsNet.Length.FromMeters(Finest), new SurfaceMeasures((WallMeasure.All.Map(static measure => measure.Property) + LaidObject.Reads).Distinct().Strict())));

    private readonly RhinoDoc _document;
    private readonly Atom<Seq<SurfaceTarget>> _asked = Atom(Seq<SurfaceTarget>());
    private readonly Ref<BuildingReading> _reading = Ref(BuildingReading.Empty);
    private readonly Atom<Option<WallMeasure>> _held = Atom(Option<WallMeasure>.None);
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _work = Ref(Option<Owned<ForkIO<Unit>>>.None);
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _colors = Ref(Option<Owned<ForkIO<Unit>>>.None);

    private Building(RhinoDoc document) => _document = document;

    private static Building Of(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(Building), _ => new Building(doc));

    internal static IO<BuildingReading> Read(RhinoDoc doc) => Of(doc)._reading.ValueIO;

    internal static HostEvent<Unit> Changed(RhinoDoc doc) => HostEvent.Of(Of(doc)._reading).Signal();

    internal static IO<Unit> Ask(RhinoDoc doc, Seq<SurfaceTarget> walls)
        => Of(doc)._asked.SwapMaybeIO(held => Conversions.Present(held != walls, walls)).Map(unit);

    internal static IO<Unit> Show(RhinoDoc doc, Option<WallMeasure> held)
        => Of(doc)._held.SwapMaybeIO(prior => Conversions.Present(prior != held, held)).Map(unit);

    internal static IO<Unit> Load { get; } = when(IO.lift(static () => FormedMaterial.Forming.IsSucc), DocumentEvents.Each(static doc => Forming.Follow(doc))).As();

    internal static IO<Unit> Follow(RhinoDoc doc)
        => from scope in IO.env
           let building = Of(doc)
           let measured = building.Restarted.Scoped(Some(scope))
           from asked in HostEvent.Of(building._asked).Within(_ => measured)
           from moved in DocumentEvents.ModelChanged(doc).PerTurn().Within(_ => when(!building._asked.Value.IsEmpty, measured).As())
           from colored in (HostEvent.Of(building._held).Signal()
                   + HostEvent.Of(building._reading).Distinct(static _ => unit, static reading => reading.Walls.Map(static wall => wall.Among).Strict()).Signal())
               .PerTurn().Within(_ => building.Colored.Scoped(Some(scope)))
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
           from held in _reading.ValueIO
           from stale in Forming.Measurement.Stale(_document, held.Walls)
           from settled in stale.IsEmpty && held.Covers(reached) ? Told(static now => now with { IsMeasuring = false, Refusal = None }) : Replaced(reached)
           select settled;

    private IO<Unit> Replaced(Seq<ReachedSurface> reached)
        => (from earlier in _reading.Exchange(static held => held with { IsMeasuring = true, Refusal = None })
            from made in Scopes.Acquired(Forming.Measurement.Measure(_document, reached, earlier.Walls), fresh => Released(fresh, earlier.Walls))
            from read in MaterialBake.InBackground(IO.lift(() => BuildingReading.Of(made)))
            from settled in Settled(read)
            select settled).BracketFail();

    private IO<Unit> Told(Func<BuildingReading, BuildingReading> change) => _reading.Exchange(change).Map(static _ => unit);

    private IO<Unit> Settled(BuildingReading next)
        => Scopes.Clear(_colors) >> _reading.Exchange(_ => next).Bind(prior => Released(prior.Walls, next.Walls));

    private static IO<Unit> Released(Seq<MeasuredObject> walls, Seq<MeasuredObject> kept)
        => IO.lift(() => Calls.Disposed(walls.Filter(wall => !kept.Exists(held => ReferenceEquals(held.Mesh, wall.Mesh)))));

    // --- [COLORS]

    private IO<Unit> Colored
        => from held in _held.ValueIO
           from reading in _reading.ValueIO
           from drawn in (from measure in held from spread in reading.Spreads.Find(measure) select Shown(reading.Walls, measure, spread)).Match(
               Some: shown => Scopes.Replace(_colors, Scopes.Forked(+(shown | @catch(static error => !error.Is(Errors.Cancelled),
                   error => Told(now => now with { Refusal = Some(error) }))))).Map(unit),
               None: () => Scopes.Clear(_colors) >> when(reading.Colors.IsSome, Told(static now => now with { Colors = None })).As())
           select unit;

    private IO<Unit> Shown(Seq<MeasuredObject> walls, WallMeasure measure, AreaDistribution spread)
        => from colors in walls.Show(_document, measure.Property,
               new ColorScale.Continuous(measure.Scale, new ColorRamp.Mapped(Colourmaps.Viridis)).Fitted(new Interval(spread.ValueAt(Extremes), spread.ValueAt(1d - Extremes))), measure.Lane)
           from told in Told(now => now with { Colors = Some(colors) })
           select told;

    // --- [FORMING]

    internal static IO<Seq<ReachedSurface>> Wearing(StudioState state)
        => IO.lift(state.Stored.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))).Bind(entry => new MaterialTarget.Uses(entry.Id).Reached(state.Document));

    private static IO<Seq<ReachedSurface>> Shared(StudioState state, Seq<PlacedObject> changed)
        => changed.IsEmpty || FormedMaterial.Forming.IsFail ? IO.pure(Seq<ReachedSurface>())
            : Wearing(state).Bind(rows => rows.Filter(row => row.Placed.Within.IsEmpty && changed.Exists(placed => placed.Path == row.Placed.Path)).Strict()
                .FilterM(row => new SurfaceTarget(row.Placed.Object.Id, row.Faces.Head.IfNone(ComponentIndex.Unset)).Material(state.Document).Map(static worn => worn is DesignMaterial))).Bracket();

    internal static IO<Unit> Write(StudioState state, string label, Seq<PlacedObject> changed, IO<Unit> edit) {
        IO<Unit> alone = Commits.Commit(state.Document, label, edit);
        IO<Seq<ReachedSurface>> unformed = Shared(state, changed);
        return unformed.Bind(shared => shared.IsEmpty ? alone
            : +(Forming.Assign(state.Document, shared, (label, edit)).Map(static _ => unit)
                | @catch(static error => !error.IsCancellation, error => unformed.Bind(left => unless(left.IsEmpty, alone).As()).Map(_ => Session.Failed(error, nameof(ObjectForming))))));
    }

    // --- [CONTROLS]

    private static MaterialTarget Walls(StudioState state) => new MaterialTarget.Surfaces(state.Selected.Map(static row => row.Target).Strict());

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
        },
        Row.Run<StudioState>("Form on These Walls", static state => Forming.Assign(state.Document, Walls(state)).Bind(static made =>
            IO.lift(Fault.Unless(!made.IsEmpty, RhinoReason.Missing, nameof(DesignMaterial))))) with {
            Shown = static state => FormedMaterial.Forming.IsSucc && state.Bench.Guided && !state.Selected.IsEmpty && !state.Selected.ForAll(static row => row.IsFormed),
            Help = "Give the selected walls maps of their own, sheltered, rained on and worn as they stand here. They keep the shared design, and form again when the building changes.",
        },
        Row.Run<StudioState>("Show the Shared Maps", static state => ObjectForming.Release(state.Document, Walls(state)).Map(static _ => unit)) with {
            Shown = static state => state.Selected.Exists(static row => row.IsFormed),
            Help = "Let the selected walls show the repeating material again, as it looks away from any building.",
        },
        Row.Show<StudioState>("Colors", static state => state.Measured.Colors.Bind(static colors => colors.Legend.ToOption())
            .Map<View>(static legend => legend with { StaysWhileHeld = true }).IfNone(View.Empty)) with {
            Shown = static state => state.Measured.Colors.IsSome,
        },
        new Group<StudioState>(WallMeasure.All.Map(static measure => Row.Of<StudioState, bool>(measure.Name,
                state => Some(state.Bench.Colored == Some(measure)), (state, held) => state with { Bench = state.Bench with { Colored = held ? Some(measure) : None } })
            .Drawn(static held => new Toggle(held) { Kind = ControlKind.Momentary, Content = [new View.Text("Show")] }) with {
            Help = measure.Property is material_property.visibility ? measure.Help : $"{measure.Help} A control that follows it still reads its usual value on a wall formed for itself.",
            Shown = state => state.Bench.Guided && state.Measured.Spreads.ContainsKey(measure),
        }).Map(static Row<StudioState> (row) => row)) { Name = "On these walls", Help = "Hold Show to see a measure on the walls in color." }) {
        Name = "This building",
        Shown = static state => state.Finish.IsSome,
    };
}
