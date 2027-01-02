using System.Threading.Channels;
using MaterialStudio.Surfaces;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using UnitsNet.Units;
using Wacton.Unicolour.Datasets;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record BuildingSite {
    internal const double Driven = double.Pi / 6d;

    public double RainFrom { get; init; }
    public double Slant { get; init; }
    public Option<double> Ground { get; init; }
    public Seq<Guid> Shelter { get; init; }

    internal SurfaceMeasurement On(RhinoDoc doc, Plane compass, SurfaceMeasurement usual) {
        ((double east, double north), (double level, double down)) = (double.SinCos(RainFrom), double.SinCos(Slant));
        Vector3d fall = -level * (north * compass.YAxis + east * compass.XAxis) - down * Vector3d.ZAxis;
        return usual with {
            Measures = usual.Measures with { Rain = usual.Measures.Rain with { Fall = new System.Numerics.Vector3((float)fall.X, (float)fall.Y, (float)fall.Z) } },
            Ground = Ground.Map(static height => UnitsNet.Length.FromMeters(Quantities.Exact(height))),
            Shelter = Some(Shelter.Filter(id => doc.Layers.FindId(id) is { IsDeleted: false }).Map(static id => new ComponentRef<Layer>(id)).Strict()).Filter(static layers => !layers.IsEmpty)
                .Map<ObjectTarget>(layers => new ObjectTarget.Intersect([usual.Shelter, new ObjectTarget.On(layers) { Sublayers = true }])).IfNone(usual.Shelter),
        };
    }
}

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
    public Option<double> Ground { get; init; }
    public Plane Compass { get; init; } = Plane.WorldXY;

    internal static BuildingReading Of(Seq<MeasuredObject> walls)
        => new(walls, Asked.Choose(measure => MeasuredSurface.Spread(walls.Map(static wall => wall.Surface), measure.Property, measure.Lane).ToOption()
            .Map(spread => measure with { Spread = Some(spread) })).Strict());

    internal BoundingBox Bounds { get; } = Walls.Fold(BoundingBox.Empty, static (box, wall) => BoundingBox.Union(box, wall.Mesh.GetBoundingBox(wall.Placement)));

    internal Option<(MeasuredProperty Measure, ColorScale Colors)> Colored(Option<MaterialProperty> property)
        => from measure in Measures.Find(measure => Some(measure.Property) == property)
           from spread in measure.Spread
           select (measure, new ColorScale.Continuous(measure.Scale, new ColorRamp.Mapped(Colourmaps.Viridis)).Fitted(new Interval(spread.ValueAt(Extremes), spread.ValueAt(1d - Extremes))));

    internal bool Covers(Seq<ReachedSurface> reached)
        => Walls.Map(static wall => (wall.Path, wall.Faces)) == reached.Map(static row => (row.Placed.Path, row.Faces));
}

internal sealed class Building {
    private const double Finest = 1d / 256d;

    private static readonly ObjectForming s_forming = new(new SurfaceMeasurement(
        UnitsNet.Length.FromMeters(Finest), new SurfaceMeasures(BuildingReading.Asked.Map(static measure => measure.Property).Strict())));

    internal static DocumentData<BuildingSite> Stored { get; } = new(DictionaryCodec.Json<BuildingSite>(nameof(BuildingSite), version: 1), new BuildingSite(), static (doc, _) => Site(doc), Put);

    internal static CommandDefinition ApplyDesign { get; } = new("ApplyMaterialDesign", static run =>
        from selection in SurfaceTarget.Selected(run.Document)
        from ready in IO.lift(Fault.Unless(!selection.IsEmpty, RhinoReason.Missing, nameof(SurfaceTarget)))
        from file in run.Ask("Material design file", new FileRequest(new FileRules(FileChoice.Open)))
        from finish in MaterialFinish.Open(file)
        from forming in Forming(run.Document)
        let target = new MaterialTarget.Surfaces(selection)
        from applied in run.Commit("Apply Material Design",
            from reached in ObjectForming.Walls(run.Document, target)
            from pieces in Instances.Separate(run.Document, reached.Map(static row => row.Placed).Filter(static piece => piece.Part.IsSome && ObjectForming.CanForm(piece)).Strict())
            let surfaces = selection.Filter(row => run.Document.Objects.FindId(row.Object) is not InstanceObject) + pieces.Map(static piece => SurfaceTarget.Whole(piece.Object.Id))
            from design in new MaterialTarget.Surfaces(surfaces.Strict()).Assign(run.Document, finish, name: Some(Path.GetFileNameWithoutExtension(file.To())))
            from made in forming.Assign(run.Document, target)
            from worn in IO.lift(Fault.Unless(!made.IsEmpty, RhinoReason.Missing, design.Id))
            select worn)
        from refined in forming.Refine(run.Document, target)
        select refined);

    internal static IO<Unit> Load { get; } = when(IO.lift(static () => DesignMaterial.Forming.IsSucc), DocumentEvents.Each(static doc => ObjectForming.Follow(doc, Forming(doc), SiteChanged(doc)))).As();

    private readonly RhinoDoc _document;
    private readonly Atom<BuildingSite> _site = Atom(new BuildingSite());
    private readonly Atom<Seq<SurfaceTarget>> _asked = Atom(Seq<SurfaceTarget>());
    private readonly Channel<Unit> _meshes = Channel.CreateBounded<Unit>(1);
    private readonly Ref<BuildingReading> _reading = Ref(BuildingReading.Empty);

    private Building(RhinoDoc document) => _document = document;

    internal static int Side => s_forming.Side;

    private static Building Of(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(Building), _ => new Building(doc));

    internal static IO<BuildingReading> Read(RhinoDoc doc) => Of(doc)._reading.ValueIO;
    internal static IO<BuildingSite> Site(RhinoDoc doc) => Of(doc)._site.ValueIO;
    internal static HostEvent<Unit> Changed(RhinoDoc doc) => HostEvent.Of(Of(doc)._reading).Signal() + HostEvent.Of(Of(doc)._site).Signal();

    private static HostEvent<Unit> SiteChanged(RhinoDoc doc)
        => HostEvent.Of(Of(doc)._site).Signal() + DocumentEvents.PropertiesChanged.In(doc).Signal()
            + RenderEvents.SettingsChanged.In(doc).Choose(static change => Conversions.Present(change.Setting is RenderSetting.GroundPlane, unit));

    internal static IO<Unit> Place(RhinoDoc doc, string label, BuildingSite site) => UndoRecords.Write(doc, label, Site(doc), held => Put(doc, held), site);
    private static IO<Unit> Put(RhinoDoc doc, BuildingSite site) => Of(doc)._site.SwapIO(_ => site).Map(unit);

    private static IO<Plane> Compass(RhinoDoc doc) => EarthAnchor.Read(doc, static anchor => Fin.Succ(anchor.GetModelCompass())).Map(static placed => placed.IfNone(Plane.WorldXY));

    internal static IO<ObjectForming> Forming(RhinoDoc doc)
        => from site in Site(doc)
           from compass in Compass(doc)
           from measurement in IO.lift(() => site.On(doc, compass, s_forming.Measurement)).OnMainThread
           select s_forming with { Measurement = measurement, Settings = WallArches.Settings(doc) };

    internal static IO<Unit> Ask(RhinoDoc doc, Seq<SurfaceTarget> walls)
        => Of(doc)._asked.SwapMaybeIO(held => Conversions.Present(held != walls, walls)).Map(unit);

    internal static IO<Unit> Follow(RhinoDoc doc)
        => from building in IO.lift(() => Of(doc))
           from released in Scopes.Released(Ask(doc, []) >> building.Settled(BuildingReading.Empty))
           from measured in (HostEvent.Of(building._asked).Signal() + (SiteChanged(doc) + DocumentEvents.ModelChanged(doc)).Choose(_ => Conversions.Present(!building._asked.Value.IsEmpty, unit)))
               .Within(_ => building.Renewed, Rasm.RhinoCommon.Events.Delivery.Latest)
           select unit;

    // --- [MEASURING]

    private IO<Unit> Renewed
        => _asked.ValueIO.Bind(walls => walls.IsEmpty ? Settled(BuildingReading.Empty) : Measured(walls)).OnMainThread
            | @catch(RhinoResults.NotCancelled, error => Told(held => held with { IsMeasuring = false, Refusal = Some(error) }));

    private IO<Unit> Measured(Seq<SurfaceTarget> walls)
        => from reached in ObjectForming.Walls(_document, new MaterialTarget.Surfaces(walls))
           from held in _reading.ValueIO
           from forming in Forming(_document)
           from stale in forming.Measurement.Stale(_document, held.Walls)
           from settled in stale.IsEmpty && held.Covers(reached) ? Told(static now => now with { IsMeasuring = false, Refusal = None }) : Replaced(forming.Measurement, reached)
           select settled;

    private IO<Unit> Replaced(SurfaceMeasurement measurement, Seq<ReachedSurface> reached)
        => (from earlier in _reading.Exchange(static held => held with { IsMeasuring = true, Refusal = None })
            from made in Scopes.Acquired(measurement.Measure(_document, reached, earlier.Walls), fresh => _reading.ValueIO.Bind(now => SurfaceMeasurement.Dropped(fresh, now.Walls)))
            from read in IO.lift(() => BuildingReading.Of(made)).OffMainThread
            from ground in measurement.Level(_document)
            from compass in Compass(_document)
            from settled in Settled(read with { Ground = ground, Compass = compass })
            select settled).BracketFail();

    private IO<Unit> Told(Func<BuildingReading, BuildingReading> change) => _reading.Exchange(change).Map(static _ => unit);

    private IO<Unit> Settled(BuildingReading next)
        => Scopes.Serialized(_meshes, _reading.Exchange(_ => next).Bind(prior => SurfaceMeasurement.Dropped(prior.Walls, next.Walls)).Uninterrupted);

    // --- [VIEW]

    internal static Widget Model(WidgetState<StudioState> state) {
        BuildingReading measured = state.Value.Measured;
        return !state.Value.Bench.Guided || !state.Session.Shows(StudioTools.Edit) || measured.Walls.IsEmpty ? Widget.Empty
            : Sited(state, measured, measured.Bounds) + measured.Colored(state.Value.Bench.Colored).Map(held => Deferred(state.Value, held.Measure.Property,
                MeasuredObject.Show(state.Value.Document, measured.Walls, held.Measure.Property, held.Colors, held.Measure.Lane).Map(static _ => Widget.Empty))).IfNone(Widget.Empty);
    }

    private static Widget Deferred(StudioState state, object key, IO<Widget> draw)
        => Widget.Deferred((key, state.Measured.Walls), IO.lift(() => Of(state.Document)).OnMainThread.Bind(building =>
            Scopes.Serialized(building._meshes, building._reading.ValueIO.Bind(now => now.Walls == state.Measured.Walls ? draw : IO.pure(Widget.Empty)))), requiredForPresentation: false);

    private static Widget Sited(WidgetState<StudioState> state, BuildingReading measured, BoundingBox bounds) {
        const double Around = 0.6;
        Bound<double> ground = state.Of(s_ground.Member);
        double slack = state.Value.Units.Tolerances.Absolute;
        double level = ground.Value.IfNone(bounds.Min.Z);
        Point3d foot = bounds.Center with { Z = double.Abs(level - bounds.Min.Z) <= slack ? bounds.Min.Z + slack : level };
        Ray3d rise = new(bounds.Corner(minX: true, minY: true, minZ: true) with { Z = 0d }, Vector3d.ZAxis);
        WidgetRole role = state.Value.Site.Ground.IsSome || measured.Ground.IsSome ? WidgetRole.Line : WidgetRole.Guide;
        Bound<double> height = state.Of(s_slant.Member.Mapped(static slant => double.Pi / 2d - slant, static up => double.Pi / 2d - up,
            Some<Func<StudioState, Domain<double>>>(static _ => new Domain<double>.Measured(Scale.Angle.Within(0d, double.Pi / 2d)))));
        return Manipulators.Sky(state.Of(s_from.Member), height, measured.Compass with { Origin = foot }, Around * double.Hypot(bounds.Diagonal.X, bounds.Diagonal.Y), falls: true)
            + Handles.Along(ground, rise).Arrowed(new Plane(rise.Position, rise.Direction), 6d, 18d)
            + Deferred(state.Value, (foot.Z, role), IO.lift(() => {
                Seq<Primitive> crossed = measured.Walls.Bind(wall => Crossed(wall, new Plane(foot, Vector3d.ZAxis))).Strict();
                return crossed.IsEmpty ? Widget.Empty : new WidgetPart(crossed) { Role = role };
            }).OffMainThread);

        static Seq<Primitive> Crossed(MeasuredObject wall, Plane ground)
            => wall.Placement.TryGetInverse(out Transform back) && ground.Transform(back)
                ? Conversions.Rows(Rhino.Geometry.Intersect.Intersection.MeshPlane(wall.Mesh, ground)).Map<Primitive>(line => new Primitive.Path(toSeq(line).Map(at => (ScalarPoint)(wall.Placement * at)).Strict())) : [];
    }

    // --- [FORMING]

    internal static IO<Seq<ReachedSurface>> Wearing(StudioState state)
        => state.Stored.Traverse(entry => new MaterialTarget.Uses(entry.Id).Reached(state.Document)).As().Map(static rows => rows.IfNone([]));

    private static IO<Seq<ReachedSurface>> Shared(StudioState state, Seq<PlacedObject> own)
        => own.IsEmpty || DesignMaterial.Forming.IsFail ? IO.pure(Seq<ReachedSurface>())
            : Wearing(state).Bind(rows => rows.Filter(row => ObjectForming.CanForm(row.Placed) && own.Exists(placed => placed.Path == row.Placed.Path)).Strict()
                .FilterM(row => row.Material(state.Document).Map(static worn => worn is DesignMaterial))).Bracket();

    internal static IO<Unit> Write(StudioState state, string label, Seq<(PlacedObject Placed, MaterialOverrides Overrides)> walls, IO<Unit> design) {
        FrozenDictionary<Seq<Guid>, MaterialOverrides> stated = walls.ToFrozenDictionary(static wall => wall.Placed.Path, static wall => wall.Overrides);
        IO<Unit> edit = design >> MaterialOverrides.Edit(state.Document, walls.Map(static wall => wall.Placed).Strict(), (placed, _) => stated[placed.Path], Some(ObjectModes.Ignored)).Map(static _ => unit);
        IO<Unit> alone = Commits.Commit(state.Document, label, edit);
        IO<Seq<ReachedSurface>> unformed = Shared(state, walls.Filter(static wall => wall.Overrides != new MaterialOverrides(wall.Overrides.Usual)).Map(static wall => wall.Placed).Strict());
        return unformed.Bind(shared => shared.IsEmpty ? alone
            : Form(state.Document, shared, (label, edit))
                | @catch(RhinoResults.NotCancelled, error => unformed.Bind(left => unless(left.IsEmpty, alone).As()).Map(_ => Session.Failed(error, nameof(ObjectForming)))));
    }

    private static IO<Unit> Form(RhinoDoc doc, Seq<ReachedSurface> surfaces, Option<(string Name, IO<Unit> Change)> edit = default)
        => (from forming in Forming(doc)
            from shared in surfaces.Filter(static row => ObjectForming.CanForm(row.Placed) && row.Placed.IsShared).Strict()
                .FilterM(row => row.Material(doc).Map(static material => material is DesignMaterial || ObjectForming.IsFormed(material)))
            let blocks = shared.Map(static row => (Owner: row.Placed.Owner.Id, row.Placed.Part, Definitions: row.Placed.Within.Map(static block => block.InstanceDefinition.Id).Strict())).Strict()
            let count = blocks.Map(static row => row.Owner).Distinct().Count
            from warned in when(count > 0, Notice.Tell(LocalText.Write("Forming will give walls in {count, number} shared block instances their own definitions. They will stop following edits to the original blocks.", ("count", count)))).As()
            from made in forming.Assign(doc, surfaces, edit)
            from formed in IO.lift(Fault.Unless(!made.IsEmpty, RhinoReason.Missing, nameof(DesignMaterial)))
            from changed in blocks.FilterM(row => Instances.Current(doc, row.Owner, row.Part).Map(piece => row.Definitions != piece.Within.Map(static block => block.InstanceDefinition.Id).Strict()))
            let separate = changed.Map(static row => row.Owner).Distinct().Count
            from told in when(separate > 0, Notice.Tell(LocalText.Write("{count, number} block instances now have separate definitions and no longer follow edits to the original blocks.", ("count", separate)))).As()
            select unit).Bracket().OnMainThread;

    // --- [CONTROLS]

    private static readonly Field<StudioState, double> s_from = Row.Of<StudioState, double>("Rain comes from", static state => Some(state.Site.RainFrom),
        static (state, from) => state with { Site = state.Site with { RainFrom = from, Slant = state.Site.Slant > 0d ? state.Site.Slant : BuildingSite.Driven } },
        static _ => new Domain<double>.Measured(Scale.Angle.Within(0d, double.Tau) with {
            Curve = new ScaleCurve.Periodic(double.Tau),
            Detents = Seq("North", "Northeast", "East", "Southeast", "South", "Southwest", "West", "Northwest").Map(static (side, index) => new Detent(index * double.Pi / 4d, side)).Strict(),
        })) with {
        Shown = static state => state.Bench.Guided,
        Help = "Clockwise from north, as the model's earth anchor has it, or from the y axis. Rain that fell straight down slants once it has a side. The ring on the ground turns it too.",
    };

    private static readonly Field<StudioState, double> s_slant = Row.Of<StudioState, double>("Rain slants", static state => Some(state.Site.Slant),
        static (state, slant) => state with { Site = state.Site with { Slant = slant } }, static _ => new Domain<double>.Measured(Scale.Angle.Within(0d, double.Pi / 2d) with { Usual = Some((0d, double.Pi / 3d)) })) with {
        Shown = static state => state.Bench.Guided,
        Help = "Angle off the vertical. The harder the wind, the further up a wall the rain reaches.",
    };

    private static readonly Field<StudioState, double> s_ground = Row.Of<StudioState, double>("Ground at",
        static state => state.Site.Ground || (state.Measured.Ground || Conversions.Present(!state.Measured.Walls.IsEmpty, state).Map(static held => held.Measured.Bounds.Min.Z))
            .Map(height => Quantities.From(height, state.Units.Length).Meters.ToDouble()),
        static (state, height) => state with { Site = state.Site with { Ground = Some(height) } }, static _ => new Domain<double>.Measured(Scale.Length)) with {
        Shown = static state => state.Bench.Guided && !state.Measured.Walls.IsEmpty,
        Help = "Height the ground meets the walls at. Splash and damp rise from it. Drag the arrow at the corner of the walls, or type it. A line shows where it meets them. Until then Rhino's ground plane is the ground.",
    };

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
        s_from, s_slant, s_ground,
        StudioTools.Note("No ground", static state => Conversions.Present(state.Bench.Guided && !state.Measured.Walls.IsEmpty && state.Site.Ground.IsNone && state.Measured.Ground.IsNone,
            "Rhino's ground plane is off, so nothing splashes the walls. Set the height above to give them a ground.")),
        Row.Change<StudioState>("Use Rhino's Ground Plane", static state => state with { Site = state.Site with { Ground = None } }) with { Shown = static state => state.Bench.Guided && state.Site.Ground.IsSome },
        Row.Each<StudioState, Guid>("Counts as shelter", static state => Some(state.Site.Shelter), static (state, layers) => state with { Site = state.Site with { Shelter = layers } }) with {
            Ordered = false,
            Shown = static state => state.Bench.Guided && !state.Site.Shelter.IsEmpty,
            Face = static (state, id) => new Item<Guid>(Named(state, id).IfNone("Layer that is gone")),
            Help = "What stands on these layers and those under them keeps rain and sky off the walls, wets them and is dripped on. Without one, everything visible does.",
        },
        StudioTools.Note("Shelter", static state => Conversions.Present(state.Bench.Guided && state.Site.Shelter.ForAll(id => Named(state, id).IsNone), "Everything visible counts as shelter.")),
        Row.Choose<StudioState, Guid>("Narrow Shelter to a Layer", static state => toSeq(state.ShelterLayers.Map(static layer => layer.Id).Except(state.Site.Shelter)).Strict(),
            static (state, id) => state with { Site = state.Site with { Shelter = state.Site.Shelter.Add(id) } }) with {
            Shown = static state => state.Bench.Guided,
            Face = static (state, id) => new Item<Guid>(Named(state, id).IfNone(id.ToString())),
        },
        Row.Change<StudioState>("Count Everything Visible", static state => state with { Site = state.Site with { Shelter = [] } }) with { Shown = static state => state.Bench.Guided && !state.Site.Shelter.IsEmpty },
        StudioTools.Note("Block definitions", static state => Conversions.Present(state.Bench.Guided && state.Selected.Exists(static row => row.Block.IsSome),
            "Forming a shared block gives it a separate definition. Later edits to the original block will no longer reach it.")),
        Row.Run<StudioState>("Form on These Walls", static state => ObjectForming.Walls(state.Document, Walls(state)).Bind(rows => Form(state.Document, rows))) with {
            Shown = static state => DesignMaterial.Forming.IsSucc && state.Bench.Guided && !state.Selected.IsEmpty && !state.Selected.ForAll(static row => row.IsFormed),
            Help = "Give the selected walls maps of their own, sheltered, rained on and worn as they stand here. They keep the shared design, and form again when the building changes.",
        },
        Row.Run<StudioState>("Show the Shared Maps", static state => ObjectForming.Release(state.Document, Walls(state)).Bind(static given => when(given.Kept > 0, Notice.Tell(LocalText.Write(
            "{count, plural, one {One material formed for these walls stays} other {{count, number} materials formed for these walls stay}} in the model, as another object or a saved snapshot may show them.",
            ("count", given.Kept)))).As())) with {
            Shown = static state => state.Selected.Exists(static row => row.IsFormed || row.Block.IsSome),
            Help = "Let the selected walls show the repeating material again, as it looks away from any building.",
        },
        Row.Run<StudioState>("Clear Material", static state => Walls(state).Clear(state.Document).Map(unit)) with {
            Shown = static state => !state.Selected.IsEmpty,
            Help = "Use the layer material on selected objects and the object material on selected faces. Keep the designs and repairs.",
        },
        Row.Show<StudioState>("Colors", static state => state.Measured.Colored(state.Bench.Colored).Bind(static held => held.Colors.Legend.ToOption())
            .Map<View>(static legend => legend with { RampAxis = PhysicalAxis.Horizontal, StaysWhileHeld = true }).IfNone(View.Empty)) with {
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

    private static Option<string> Named(StudioState state, Guid layer) => state.ShelterLayers.Find(row => row.Id == layer).Map(static row => row.Name);
    private static MaterialTarget.Surfaces Walls(StudioState state) => new(state.Targets);
}
