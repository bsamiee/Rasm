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
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Traversals;
using Rhino;
using UnitsNet.Units;
using Wacton.Unicolour.Datasets;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record BuildingReading(Seq<MeasuredObject> Walls, Seq<MeasuredProperty> Measures) {
    private const double Extremes = 0.02;
    private static readonly Scale s_share = Scale.Of(RatioUnit.Percent, 1d).Above(0d);

    internal static BuildingReading Empty { get; } = new([], []);

    internal static Seq<MeasuredProperty> Asked { get; } = [
        new(MaterialProperty.Visibility, "Open sky") { Scale = Scale.Percent, Help = "How much of the sky each place sees. Sheltered places are low." },
        new(MaterialProperty.Rain, "Driving rain") { Scale = s_share, Help = "Rain that reaches the wall, against what the same face takes in the open." },
        new(MaterialProperty.Flow, "Water running down") { Lane = 1, Help = "Length of wall above whose rain passes here." },
        new(MaterialProperty.Splash, "Splash from the ground") { Scale = s_share, Help = "Rain thrown back up from the ground or a ledge." },
        new(MaterialProperty.ContactHeight, "Height above the ground") { Help = "Height over the line where the wall meets what it stands on." },
        new(MaterialProperty.Facing, "Facing up or down") { Lane = 2, Help = "1 on a sill that looks at the sky, 0 on a wall, -1 on a soffit." },
        new(MaterialProperty.EdgeDistance, "Outside edges") { Scale = Scale.Length.Below(0d), Help = "Distance to the nearest arris, counted down from 0 at the edge." },
        new(MaterialProperty.CornerDistance, "Inside corners") { Help = "Distance to the nearest inside corner." },
        new(MaterialProperty.Contact, "Gap to the next piece") { Help = "Way through the air to the nearest other piece." },
    ];

    public bool IsMeasuring { get; init; }
    public Option<Error> Refusal { get; init; }

    internal static BuildingReading Of(Seq<MeasuredObject> walls)
        => new(walls, Asked.Choose(measure => MeasuredSurface.Spread(walls.Map(static wall => wall.Surface), measure.Property, measure.Lane).ToOption()
            .Map(spread => measure with { Spread = Some(spread) })).Strict());

    internal Option<(MeasuredProperty Measure, ColorScale Colors)> Colored(Option<MaterialProperty> property)
        => from measure in Measures.Find(measure => Some(measure.Property) == property)
           from spread in measure.Spread
           select (measure, new ColorScale.Continuous(measure.Scale, new ColorRamp.Mapped(Colourmaps.Viridis)).Fitted(new Interval(spread.ValueAt(Extremes), spread.ValueAt(1d - Extremes))));

    internal bool Covers(Seq<ReachedSurface> reached)
        => Walls.Map(static wall => (wall.Path, wall.Faces)) == reached.Map(static row => (row.Placed.Path, row.Faces));
}

internal sealed class Building {
    private const double Finest = 1d / 256d;

    internal static ObjectForming Forming { get; } = new(new SurfaceMeasurement(
        UnitsNet.Length.FromMeters(Finest), new SurfaceMeasures(BuildingReading.Asked.Map(static measure => measure.Property).Strict())));

    private readonly RhinoDoc _document;
    private readonly Atom<Seq<SurfaceTarget>> _asked = Atom(Seq<SurfaceTarget>());
    private readonly Ref<BuildingReading> _reading = Ref(BuildingReading.Empty);

    private Building(RhinoDoc document) => _document = document;

    private static Building Of(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(Building), _ => new Building(doc));

    internal static IO<BuildingReading> Read(RhinoDoc doc) => Of(doc)._reading.ValueIO;

    internal static HostEvent<Unit> Changed(RhinoDoc doc) => HostEvent.Of(Of(doc)._reading).Signal();

    internal static IO<Unit> Ask(RhinoDoc doc, Seq<SurfaceTarget> walls)
        => Of(doc)._asked.SwapMaybeIO(held => Conversions.Present(held != walls, walls)).Map(unit);

    internal static IO<Unit> Load { get; } = when(IO.lift(static () => DesignMaterial.Forming.IsSucc), DocumentEvents.Each(static doc => Forming.Follow(doc))).As();

    internal static IO<Unit> Follow(RhinoDoc doc)
        => from building in IO.lift(() => Of(doc))
           from released in Scopes.Released(building.Settled(BuildingReading.Empty))
           from measured in (HostEvent.Of(building._asked).Signal() + DocumentEvents.ModelChanged(doc).Choose(_ => Conversions.Present(!building._asked.Value.IsEmpty, unit)))
               .Within(_ => building.Renewed, Rasm.RhinoCommon.Documents.Events.Delivery.Latest)
           select unit;

    // --- [MEASURING]

    private IO<Unit> Renewed
        => _asked.ValueIO.Bind(walls => walls.IsEmpty ? Settled(BuildingReading.Empty) : Measured(walls)).OnMainThread
            | @catch(static error => !error.Is(Errors.Cancelled), error => Told(held => held with { IsMeasuring = false, Refusal = Some(error) }));

    private IO<Unit> Measured(Seq<SurfaceTarget> walls)
        => from reached in new MaterialTarget.Surfaces(walls).Reached(_document)
           from held in _reading.ValueIO
           from stale in Forming.Measurement.Stale(_document, held.Walls)
           from settled in stale.IsEmpty && held.Covers(reached) ? Told(static now => now with { IsMeasuring = false, Refusal = None }) : Replaced(reached)
           select settled;

    private IO<Unit> Replaced(Seq<ReachedSurface> reached)
        => (from earlier in _reading.Exchange(static held => held with { IsMeasuring = true, Refusal = None })
            from made in Scopes.Acquired(Forming.Measurement.Measure(_document, reached, earlier.Walls), fresh => SurfaceMeasurement.Dropped(fresh, earlier.Walls))
            from read in IO.lift(() => BuildingReading.Of(made)).OffMainThread
            from settled in Settled(read)
            select settled).BracketFail();

    private IO<Unit> Told(Func<BuildingReading, BuildingReading> change) => _reading.Exchange(change).Map(static _ => unit);

    private IO<Unit> Settled(BuildingReading next)
        => _reading.Exchange(_ => next).Bind(prior => SurfaceMeasurement.Dropped(prior.Walls, next.Walls));

    // --- [COLORS]

    internal static Widget Model(WidgetState<StudioState> state)
        => (from held in state.Value.Measured.Colored(state.Value.Bench.Colored)
            where state.Value.Bench.Guided && state.Session.Shows(StudioTools.Edit)
            select Widget.Deferred(held.Measure, MeasuredObject.Show(state.Value.Document, state.Value.Measured.Walls, held.Measure.Property, held.Colors, held.Measure.Lane)
                .Map(static _ => Widget.Empty), requiredForPresentation: false)).IfNone(Widget.Empty);

    // --- [FORMING]

    internal static IO<Seq<ReachedSurface>> Wearing(StudioState state)
        => state.Stored.Traverse(entry => new MaterialTarget.Uses(entry.Id).Reached(state.Document)).As().Map(static rows => rows.IfNone([]));

    private static IO<Seq<ReachedSurface>> Shared(StudioState state, Seq<PlacedObject> own)
        => own.IsEmpty || DesignMaterial.Forming.IsFail ? IO.pure(Seq<ReachedSurface>())
            : Wearing(state).Bind(rows => rows.Filter(row => row.Placed.Within.IsEmpty && own.Exists(placed => placed.Path == row.Placed.Path)).Strict()
                .FilterM(row => row.Material(state.Document).Map(static worn => worn is DesignMaterial))).Bracket();

    internal static IO<Unit> Write(StudioState state, string label, Seq<(PlacedObject Placed, MaterialOverrides Overrides)> walls, IO<Unit> design) {
        FrozenDictionary<Seq<Guid>, MaterialOverrides> stated = walls.ToFrozenDictionary(static wall => wall.Placed.Path, static wall => wall.Overrides);
        IO<Unit> edit = design >> MaterialOverrides.Edit(state.Document, walls.Map(static wall => wall.Placed).Strict(), (placed, _) => stated[placed.Path], Some(ObjectModes.Ignored)).Map(static _ => unit);
        IO<Unit> alone = Commits.Commit(state.Document, label, edit);
        IO<Seq<ReachedSurface>> unformed = Shared(state, walls.Filter(static wall => wall.Overrides != new MaterialOverrides(wall.Overrides.Usual)).Map(static wall => wall.Placed).Strict());
        return unformed.Bind(shared => shared.IsEmpty ? alone
            : Forming.Assign(state.Document, shared, (label, edit)).Map(static _ => unit)
                | @catch(static error => !error.IsCancellation, error => unformed.Bind(left => unless(left.IsEmpty, alone).As()).Map(_ => Session.Failed(error, nameof(ObjectForming)))));
    }

    // --- [CONTROLS]

    private static MaterialTarget Walls(StudioState state) => new MaterialTarget.Surfaces(state.Targets);

    internal static Group<StudioState> Guide { get; } = new(
        Row.Of(static (StudioState state) => state.Bench.Guided) with {
            Name = "Guided by this building",
            Help = "Measure shelter, rain, edges and ground on the selected walls, for any control to follow.",
        },
        StudioTools.Note("Measured", static state => (state.Bench.Guided, state.Measured) switch {
            (false, _) => None,
            (_, { Refusal: { IsSome: true } refusal }) => refusal.Map(static error => error.Message),
            (_, { IsMeasuring: true, Walls.IsEmpty: true }) => "Measuring the selected walls.",
            (_, { IsMeasuring: true }) => "Building changed. Measuring again.",
            (_, { Walls.IsEmpty: true }) => "Select the walls to measure.",
            _ => None,
        }),
        Row.Run<StudioState>("Form on These Walls", static state => Forming.Assign(state.Document, Walls(state)).Bind(static made =>
            IO.lift(Fault.Unless(!made.IsEmpty, RhinoReason.Missing, nameof(DesignMaterial))))) with {
            Shown = static state => DesignMaterial.Forming.IsSucc && state.Bench.Guided && !state.Selected.IsEmpty && !state.Selected.ForAll(static row => row.IsFormed),
            Help = "Give the selected walls maps of their own, sheltered, rained on and worn as they stand here. They keep the shared design, and form again when the building changes.",
        },
        Row.Run<StudioState>("Show the Shared Maps", static state => ObjectForming.Release(state.Document, Walls(state)).Bind(static given => when(given.Kept > 0, Notice.Tell(LocalText.Write(
            "{count, plural, one {One material formed for these walls stays} other {{count, number} materials formed for these walls stay}} in the model, as another object or a saved snapshot may show them.",
            ("count", given.Kept)))).As())) with {
            Shown = static state => state.Selected.Exists(static row => row.IsFormed),
            Help = "Let the selected walls show the repeating material again, as it looks away from any building.",
        },
        Row.Show<StudioState>("Colors", static state => state.Measured.Colored(state.Bench.Colored).Bind(static held => held.Colors.Legend.ToOption())
            .Map<View>(static legend => legend with { StaysWhileHeld = true }).IfNone(View.Empty)) with {
            Shown = static state => state.Bench.Guided && state.Bench.Colored.IsSome,
        },
        new Group<StudioState>(BuildingReading.Asked.Map(static measure => Row.Of<StudioState, bool>(measure.Name,
                state => Some(state.Bench.Colored == Some(measure.Property)), (state, held) => state.With(bench => bench with { Colored = held ? Some(measure.Property) : None }))
            .Drawn(static held => new Toggle(held) { Kind = ControlKind.Momentary, Content = [new View.Text("Show")] }) with {
            Help = measure.Help,
            Shown = state => state.Bench.Guided && state.Measured.Measures.Exists(held => held.Property == measure.Property),
        }).Map(static Row<StudioState> (row) => row)) { Name = "On these walls", Help = "Any control can follow one of these. Hold Show to see it on the walls in color." }) {
        Name = "This building",
        Shown = static state => state.Finish.IsSome,
    };
}
