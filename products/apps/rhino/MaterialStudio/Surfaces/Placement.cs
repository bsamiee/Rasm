using System.Globalization;
using MaterialStudio.Delivery;
using NetTopologySuite.Geometries;
using NetTopologySuite.Triangulate.Polygon;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Placement {
    // --- [SETTING_OUT]

    private static readonly Field<StudioState, double> s_along = Start("First brick along", static held => held.Along, static (held, at) => held with { Along = at },
        static (state, held) => Within(held, 0d, held.Reach) with {
            Landmarks = held.Uprights(Numbers(state, held)).Map(line => new Landmark(Meters(held, line.At), line.Name)).Strict(),
        });

    private static readonly Field<StudioState, double> s_up = Start("First course up", static held => held.Up, static (held, at) => held with { Up = at },
        static (state, held) => Within(held, 0d, held.Height) with {
            Landmarks = held.Ledges.Map(ledge => ledge.Below
                ? new Landmark(Meters(held, ledge.At - Numbers(state, held).Map(static bond => bond.Brick.Height).IfNone(0d)), $"Course ends at {state.Units.Format(ledge.At)}")
                : new Landmark(Meters(held, ledge.At), $"Course starts at {state.Units.Format(ledge.At)}")).Strict(),
        });

    private static readonly Field<StudioState, double> s_return = Start("Shift at a corner", static held => held.Return, static (held, at) => held with { Return = at },
        static (state, held) => Numbers(state, held).Map(bond => Within(held, -bond.Joint, double.Max(bond.Brick.Length, held.Return)) with {
            Landmarks = [new Landmark(Meters(held, -bond.Joint), "Bricks meet at the corner"), new Landmark(0d, "Straight on"), new Landmark(Meters(held, bond.Half), "Half a brick")],
        }).IfNone(Scale.Length)) with {
        Shown = static state => state.Bench.SettingOut.Exists(static held => held.Faces.Count > 1),
        Help = "Half a brick lets the end of each corner brick show as a header on the next wall.",
    };

    private static readonly Field<StudioState, double> s_bed = Row.Of<StudioState, double>("Bed joint", static state => Beds(state).Map(static bed => bed.Width),
        static (state, width) => Beds(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(material_units.joint)))
            .Bind(bed => StudioState.Designed.Changed(state, design => design.Edit(MaterialEdit.Set(bed.Place, width)))),
        static state => new Domain<double>.Measured(Beds(state).Map(bed => bed.Finish.Design.Field(bed.Place).Bind(field => field.Property.Measure(bed.Finish.Design)).IfNone(Scale.Length) with {
            Landmarks = bed.Held.Ledges.Choose(ledge => bed.Held.Fitted(bed.Bond, ledge).Map(fit => new Landmark(Meters(bed.Held, fit.Joint) / bed.Finish.Scale,
                $"{fit.Count} courses {(ledge.Below ? "to" : "under")} {state.Units.Format(ledge.At)}"))).Strict(),
        }).IfNone(Scale.Length))) with {
        Shown = static state => Beds(state).IsSome,
        Help = "Changes the material everywhere it is used. Widths that bring whole courses to a sill or a head are marked.",
    };

    private static Field<StudioState, double> Start(string name, Func<SettingOut, double> read, Func<SettingOut, double, SettingOut> write, Func<StudioState, SettingOut, Scale> scale)
        => Row.Of<StudioState, double>(name, state => state.Bench.SettingOut.Map(held => Meters(held, read(held))),
            (state, meters) => state with {
                Bench = state.Bench with { SettingOut = state.Bench.SettingOut.Map(held => write(held, Quantities.As(UnitsNet.Length.FromMeters(Quantities.Exact(meters)), held.Units))) },
            },
            state => new Domain<double>.Measured(state.Bench.SettingOut.Map(held => scale(state, held)).IfNone(Scale.Length))) with {
            Shown = static state => state.Bench.SettingOut.IsSome,
        };

    private static double Meters(SettingOut held, double value) => Quantities.From(value, held.Units).Meters.ToDouble();

    private static Scale Within(SettingOut held, double least, double most) => Scale.Length.Within(Meters(held, least), Meters(held, most));

    // --- [BRICKS]

    private static Option<MaterialFinish> Finished(Candidate candidate) => candidate.Appearance.Bind(static held => Optional(held as MaterialFinish));

    private static Option<LaidRepeat> Bond(StudioState state, SettingOut held) => Finished(state.Shown).Bind(held.Bond);

    private static Option<LaidRepeat> Numbers(StudioState state, SettingOut held) => Finished(state.Shown).Bind(held.Nearest);

    private static Seq<(string Place, double Bed, double Turn)> Layouts(MaterialFinish finish)
        => finish.Design.Steps.Bind(static step => ((string.Equals(step.Stage.Name, nameof(material_units), StringComparison.Ordinal) ? Seq("") : []) + step.Parts<material_units>().Map(static part => $"{part}."))
            .Choose(part => from bed in step.Lanes($"{part}{nameof(material_units.joint)}[1]").Bind(static lanes => lanes.Head)
                            from turn in step.Lanes($"{part}{nameof(material_units.angle)}").Bind(static lanes => lanes.Head)
                            select (Place: $"{step.Key}.{part}{nameof(material_units.joint)}[1]", Bed: bed, Turn: turn))).Strict();

    private static bool Repeats(StudioState state) => Finished(state.Shown).ToSeq().Bind(Layouts).ForAll(static layout => layout.Turn is 0d);

    private static Option<(SettingOut Held, LaidRepeat Bond, MaterialFinish Finish, string Place, double Width)> Beds(StudioState state)
        => from held in state.Bench.SettingOut
           from finish in state.Finish
           from bond in held.Nearest(finish)
           from layout in Layouts(finish).Last
           select (held, bond, finish, layout.Place, layout.Bed);

    private static IO<LaidUnits> Traced(RhinoDoc doc, MaterialFinish finish)
        => +(LaidUnits.Read(doc, finish, UnitsNet.Length.FromMillimeters(1d)).Map(static read => read.Laid)
            | @catch(static error => error.Only(RhinoReason.Missing) || error.Only(RhinoReason.Unavailable), _ => IO.pure(new LaidUnits(finish.Width, [], []))));

    private static Option<MaterialFinish> Worn(StudioState state)
        => state.Selected.Head.Bind(static row => row.Material).Bind(id => state.Materials.Find(entry => entry.Id == id)).Bind(static entry => entry.Finish)
            .Filter(static finish => finish.IsMapped);

    private static IO<Option<SettingOut>> Read(StudioState state)
        => from worn in Worn(state).Traverse(finish => Traced(state.Document, finish).Map(laid => (Finish: finish, Laid: laid))).As()
           from found in SettingOut.Read(state.Document, state.Units, state.Selected.Map(static row => row.Target).Strict(), worn).OnMainThread
           select found;

    internal static IO<Option<SettingOut>> Existing(StudioState state) => Worn(state).IsSome ? Read(state) : IO.pure(Option<SettingOut>.None);

    internal static IO<Option<MaterialOrder>> Ordered(StudioState state)
        => from held in state.Bench.SettingOut.Match(Some: static held => IO.pure(Some(held)),
               None: () => SettingOut.Read(state.Document, state.Units, state.Selected.Map(static row => row.Target).Strict()).OnMainThread)
           from order in held.Bind(setting => state.Finish.Map(finish => (Setting: setting, Finish: finish))).Traverse(row => MaterialOrder.Of(row.Finish.Design, row.Setting.Request(row.Finish))).As()
           select order;

    private static Seq<CutUnit> Sawn(Seq<CutUnit> cuts) => cuts.Filter(static unit => !unit.Whole && !unit.Turns).Strict();

    private static string Counted(StudioState state, SettingOut held)
        => (Repeats(state), Bond(state, held)) switch {
            (false, _) => "This bond does not repeat, so the cuts on the wall are approximate.",
            (true, { IsNone: true }) => DesignMaterial.Forming.Match(
                Succ: _ => Finished(state.Shown).Exists(held.Awaits) ? "Reading the bricks from the material." : "This material has no units to cut.",
                Fail: refusal => state.Shown.Entry.Bind(entry => Optional(state.Document.RenderMaterials.Find(entry.Id) as DesignMaterial)).Exists(static stored => stored.IsFormed)
                    ? refusal.Message : "Saved. The wall shows it once a Mac opens this model."),
            (true, var read) => read.Map(bond => {
                Seq<CutUnit> cuts = held.Cuts(bond);
                Seq<CutUnit> sawn = Sawn(cuts);
                int whole = cuts.Count(static unit => unit.Whole);
                int small = sawn.Count(unit => unit.Length < bond.Half - held.Slack(bond));
                return sawn.IsEmpty
                    ? string.Create(CultureInfo.CurrentCulture, $"{whole:N0} whole, none cut.")
                    : string.Create(CultureInfo.CurrentCulture, $"{whole:N0} whole, {sawn.Count:N0} cut, {small:N0} of them shorter than half a brick. The shortest is {state.Units.Format(sawn.Map(static unit => unit.Length).Min(double.PositiveInfinity))}.");
            }).IfNone(""),
        };

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            Row.Run<StudioState>("Set Out on the Selection", static state => Read(state)
                .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Unsupported, nameof(WallFace)))))
                .Bind(held => state.Bring(bench => bench with { SettingOut = Some(held) }))) with {
                Shown = static state => state.HasMaps && !state.Selected.IsEmpty && state.Bench.SettingOut.IsNone,
                Help = "Drag where the bond starts on flat faces. It runs on around the corners between them, and nothing changes in the model until you apply it.",
                Emphasis = Emphasis.Primary,
            },
            s_along, s_up, s_return, s_bed,
            Row.Show<StudioState>("Cuts", static state => new View.Text(state.Bench.SettingOut.Map(held => Counted(state, held)).IfNone("")) { Role = TypeRole.Note }) with {
                Shown = static state => state.Bench.SettingOut.IsSome,
            },
            Row.Each<StudioState, (string Name, SettingOut Held, double Least)>("Starts", static state => state.Bench.SettingOut.Bind(held => Bond(state, held).Map(held.Starts))) with {
                Ordered = false,
                Removable = false,
                Shown = static state => state.Bench.SettingOut.Exists(held => Bond(state, held).IsSome),
                Identity = Some<Func<(string Name, SettingOut Held, double Least), Key>>(static start => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{start.Name} {start.Held.Along:R}"))),
                Face = static (state, start) => new Item<(string Name, SettingOut Held, double Least)>(start.Name) {
                    Note = Some(double.IsFinite(start.Least) ? $"Narrowest cut {state.Units.Format(start.Least)}" : "Nothing cut"),
                },
                Activated = Some<Func<StudioState, (string Name, SettingOut Held, double Least), IO<Unit>>>(static (state, start) => state.Bring(bench => bench with {
                    SettingOut = bench.SettingOut.Map(held => held with { Along = start.Held.Along }),
                })),
                Help = "Starts that meet a corner, a jamb or the middle of a pier, the longest cuts first.",
            },
            Row.Change<StudioState>("Longest Cuts", static state => state with {
                Bench = state.Bench with { SettingOut = state.Bench.SettingOut.Map(held => Bond(state, held).Map(held.Eased).IfNone(held)) },
            }) with {
                Shown = static state => state.Bench.SettingOut.Exists(held => Bond(state, held).IsSome),
                Help = "Move the start as little as it takes to keep cuts at corners and jambs at half a brick or more. Where the bond cannot, it takes the longest it can.",
            },
            Row.Run<StudioState>("Cancel Setting Out", static state => state.Bring(static bench => bench with { SettingOut = None, Beside = None })) with {
                Shown = static state => state.Bench.SettingOut.IsSome,
            }) { Name = "Set out" },
        DesignMaterial.Mapping.Under(StudioTools.Finished),
        new Group<StudioState>(
            Row.Of(Property.Of(static (StudioState state) => state.Bench.Shape) with {
                Domain = static _ => new Domain<TextureMappingType>.Offered([TextureMappingType.None, TextureMappingType.MeshMappingPrimitive,
                    TextureMappingType.BoxMapping, TextureMappingType.PlaneMapping, TextureMappingType.CylinderMapping, TextureMappingType.SphereMapping,
                    TextureMappingType.SurfaceParameters, TextureMappingType.OcsMapping]),
            }) with {
                Name = "Mapping",
                Face = static (_, shape) => new Item<TextureMappingType>(shape switch {
                    TextureMappingType.None => "As it is",
                    TextureMappingType.MeshMappingPrimitive => "Around corners",
                    TextureMappingType.BoxMapping => "Box",
                    TextureMappingType.CylinderMapping => "Cylinder",
                    TextureMappingType.SphereMapping => "Sphere",
                    TextureMappingType.PlaneMapping => "Planar",
                    TextureMappingType.SurfaceParameters => "Surface",
                    TextureMappingType.OcsMapping => "OCS",
                    _ => StateShape.Worded(shape.ToString()),
                }),
                Shown = static state => state.HasMaps,
                Help = "The pattern starts at the point you pick. Around Corners runs over everything selected, corners and reveals included. "
                    + "A round tower shows a joint opposite that point unless whole repeats fit around it, and on a dome the pattern narrows toward the crown.",
            },
            Row.Of(static (StudioState state) => state.Bench.SizesAtPick) with {
                Name = "Size with a second point",
                Shown = static state => state.HasMaps && new MappedPlacement(state.Bench.Shape).IsMeasured,
            },
            Row.Run<StudioState>("Pick a Face", static state => Picked(state, face: true)),
            Row.Run<StudioState>("Pick an Object", static state => Picked(state, face: false))) { Name = "Place by picking" },
        new Group<StudioState>(
            Row.Of(static (StudioState state) => state.Bench.ReplacesFaces) with {
                Name = "Replace per-face materials",
                Help = "When whole objects take the material, clear the materials set on their faces.",
            },
            Row.Run<StudioState>("Current Layer", static state => Layers.Table.Current(state.Document).Bind(layer =>
                state.Assign(new MaterialTarget.ByLayer(new ComponentRef<Layer>(layer.Id))))) with {
                Help = "Objects that take their material from the layer follow.",
            },
            Row.Run<StudioState>("Ground Plane", static state => state.Assign(new MaterialTarget.Ground())),
            Row.Run<StudioState>("Displace Object Mesh", static state => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                .Map(finish => MaterialBake.Of(finish, Some(state.Document))
                    .Bind(bake => bake.Displace(state.Document, finish, state.Selected.Map(static row => row.Target.Object).Distinct().Strict())))) with {
                Shown = static state => state.Finish.Exists(static finish => !finish.Displacement) && !state.Selected.IsEmpty
                    && state.Selected.ForAll(static row => !row.Target.Face.IsSet),
                Help = "Apply the height map to whole objects, in every display mode.",
            },
            Row.Run<StudioState>("Assign a Baked Copy", MaterialFiles.BakedCopy) with {
                Shown = static state => state.Finish.IsSome && !state.Selected.IsEmpty,
                Help = "A Physically Based material that keeps its source design.",
            },
            Row.Run<StudioState>("Lay the New Faces", static state => UnfoldedPlacement.Renew(state.Document, "Lay the New Faces",
                state.Selected.Map(static row => row.Target.Object).Distinct().Strict()).Map(static _ => unit)) with {
                Shown = static state => Worn(state).IsSome,
                Help = "After a wall is cut, carry its pattern onto the faces that came with the cut. The others stay where they were.",
            },
            Row.Run<StudioState>("Texture Mapping in Rhino", static state => new HostPanel(Rhino.UI.PanelIds.ObjectProperties).Show(state.Document)) with {
                Shown = static state => !state.Selected.IsEmpty,
            }) { Name = "Elsewhere" },
    ];

    // --- [HANDLES]

    internal static Widget Model(WidgetState<StudioState> state)
        => state.Value.Bench.Original || !state.Session.Exists(static session => !session.Hidden && session.Panel != PanelState.Closed && session.Tool == StudioTools.Place)
            ? Widget.Empty
            : state.Value.Bench.SettingOut.Match(Some: held => Starting(state, held), None: () => Repeating(state));

    private static Widget Starting(WidgetState<StudioState> state, SettingOut held) {
        StudioState studio = state.Value;
        Plane at = held.Starting.Frame with { Origin = held.Point(held.Up) };
        Ray3d rise = new(held.Point(0d), at.YAxis);
        Handle along = Handles.Of(new Motion.Along(state.Of(s_along.Member), new Rail(held.Course(held.Up), 0d, held.Reach)) { FollowsTangent = true })
            .Arrowed(new Plane(Point3d.Origin, Vector3d.XAxis), 20d).Gripped(grip => grip with {
                Readout = Bond(studio, held).Filter(_ => Repeats(studio)).Map(held.Least).Filter(double.IsFinite)
                    .Map(least => grip.Readout.IfNone(new Readout()) + $"  ·  narrowest cut {studio.Units.Format(least)}") || grip.Readout,
            });
        Handle up = Handles.Along(state.Of(s_up.Member), rise).Arrowed(new Plane(rise.Position, rise.Direction), 20d);
        Seq<Widget> parts = [
            along, up,
            .. Beds(studio).Map(bed => Bedded(state, held, bed.Bond, bed.Finish.Scale)).ToSeq(),
            .. Numbers(studio, held).Map<Widget>(bond => new WidgetPart(new Primitive.Path(at.Origin, at.PointAt(bond.Brick.Length, 0d),
                at.PointAt(bond.Brick.Length, bond.Brick.Height), at.PointAt(0d, bond.Brick.Height)) { Closed = true }) { Role = WidgetRole.Line }).ToSeq(),
            .. Bond(studio, held).Map(bond => Widget.Deferred((held, bond), IO.lift(() => Cuts(held, bond, Repeats(studio))), requiredForPresentation: false)).ToSeq(),
            .. state.Held ? [] : (Finished(studio.Shown).ToSeq() + studio.Rival.Bind(Finished).ToSeq()).Filter(held.Awaits).Map(finish =>
                Widget.Deferred((finish.Design, finish.Formed), Traced(studio.Document, finish).Bind(laid => studio.Bring(bench => bench with {
                    SettingOut = bench.SettingOut.Map(now => now.With(finish, laid)),
                })).Map(static _ => Widget.Empty), requiredForPresentation: false)),
        ];
        return Monoid.combine(parts);
    }

    private static Widget Bedded(WidgetState<StudioState> state, SettingOut held, LaidRepeat bond, double scale) {
        Bound<double> bed = state.Of(s_bed.Member);
        double pitch = bond.Brick.Height + bed.Value.Map(width => width * scale).IfNone(bond.Joint);
        Option<Widget> handle = held.Sill(bond).Map(sill => (sill.Count, Foot: new Ray3d(held.Point(held.Up + sill.Count * bond.Brick.Height), held.Starting.Frame.YAxis)))
            .Map<Widget>(row => Handles.Along(bed, row.Foot, row.Count * scale).Arrowed(new Plane(row.Foot.Position, row.Foot.Direction), 6d, 18d));
        Seq<Primitive> courses = state.Holds(s_bed.Member) ? held.Faces.Bind(face => face.Courses(held.Up, pitch)).Strict() : [];
        return handle.IfNone(Widget.Empty) + (courses.IsEmpty ? Widget.Empty : new WidgetPart(courses) { Role = WidgetRole.Preview });
    }

    private static Widget Cuts(SettingOut held, LaidRepeat bond, bool repeats) {
        (Seq<CutUnit> longer, Seq<CutUnit> small) = Sawn(held.Cuts(bond)).Partition(unit => unit.Length >= bond.Half - held.Slack(bond));
        return Filled(longer, WidgetStyleSheet.Ink, 0.28d) + Filled(small, WidgetStyleSheet.Refused, 0.7d)
            + (repeats ? Widget.Empty : new WidgetPart(new Primitive.Label("Cuts are approximate", held.Point(held.Height)) { Places = LabelPlace.Beside }) { Role = WidgetRole.Readout });

        Widget Filled(Seq<CutUnit> units, ColorBinding color, double alpha) {
            Seq<Point3d> corners = units.Bind(unit => {
                Geometry parts = PolygonTriangulator.Triangulate(unit.Piece);
                return toSeq(Range(0, parts.NumGeometries)).Bind(part => toSeq(parts.GetGeometryN(part).Coordinates.Take(3))).Map(corner => held.Placed(unit.Face, corner, bond, bond.Joint / 8d));
            }).Strict();
            Mesh mesh = new();
            mesh.Vertices.AddVertices(corners);
            _ = mesh.Faces.AddFaces(toSeq(Range(0, corners.Count / 3)).Map(static index => new MeshFace(3 * index, 3 * index + 1, 3 * index + 2)));
            return corners.IsEmpty ? Widget.Empty : new WidgetPart(new Primitive.Geometry(mesh)) {
                Style = new WidgetStyle { Fill = WidgetStyleSheet.Tint(color, alpha), Width = Some<Scalar>(0d), Reveal = WidgetReveal.Always },
            };
        }
    }

    private static Widget Repeating(WidgetState<StudioState> state)
        => (from surface in state.Value.Selected.Head.Filter(_ => state.Value.Finish.Exists(static finish => !finish.IsMapped))
            from frame in surface.Target.Frame(state.Document)
            let width = state.Of(StudioTools.Finished.Lift(DesignMaterial.RepeatWidth.Member))
            let turn = state.Of(StudioTools.Finished.Lift(DesignMaterial.Rotation.Member))
            let reach = Handles.Reach(width, turn, frame)
            let across = ScalarPoint.Polar(frame, width, turn)
            let up = (Scalar)turn + double.Pi / 2d
            let tile = new WidgetPart(new Primitive.Path(frame.Origin, across, across.Around(frame, width, up), ScalarPoint.Polar(frame, width, up)) {
                Closed = true,
            }) { Role = WidgetRole.Guide }
            select reach.Gripped(grip => grip with { Readout = Readout.Of($"{width}  ·  {turn}"), Tooltip = DesignMaterial.RepeatWidth.Help })
                + tile).IfNone(Widget.Empty);

    extension(MaterialPlacement placement) {
        private Widget Outline(DocumentUnits units)
            => placement.Width.Filter(_ => placement.IsMeasured).Map(length => (Length: length, Width: Quantities.As(length, units.Length), placement.Frame)).Map(row => new Widget(
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d), row.Frame.PointAt(row.Width, row.Width), row.Frame.PointAt(0d, row.Width)) {
                    Closed = true,
                }) { Role = WidgetRole.Guide },
                new WidgetPart(new Primitive.Path(row.Frame.Origin, row.Frame.PointAt(row.Width, 0d)) {
                    End = DimensionStyle.ArrowType.OpenArrow,
                }) { Role = WidgetRole.Axis },
                new WidgetPart(new Primitive.Label(units.Format(row.Length), row.Frame.PointAt(row.Width / 2d, 0d)) {
                    Places = LabelPlace.Beside,
                }) { Role = WidgetRole.Readout })).IfNone(Widget.Empty);
    }

    // --- [ACCEPTING]

    internal static Fin<IO<Unit>> Accepted(StudioState state)
        => from held in state.Bench.SettingOut.ToFin(Fault.Of(RhinoReason.Missing, nameof(SettingOut)))
           from mine in Laid(state, held, state.Shown, held.Walls(state.Bench.Beside))
           from theirs in state.Bench.Beside.Bind(wall => state.Rival.Map(other => (Other: other, Wall: wall))).Traverse(row => Laid(state, held, row.Other, Some(row.Wall))).As()
           select Settled(state, theirs.IfNone(unitIO) >> mine);

    internal static Fin<IO<Unit>> Kept(StudioState state, Candidate candidate)
        => from held in state.Bench.SettingOut.ToFin(Fault.Of(RhinoReason.Missing, nameof(SettingOut)))
           from everywhere in Laid(state, held, candidate, held.Walls())
           select Settled(state, everywhere);

    private static Fin<IO<Unit>> Laid(StudioState state, SettingOut held, Candidate candidate, Option<MaterialTarget> walls)
        => from appearance in candidate.Appearance.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialAppearance)))
           from target in walls.ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget)))
           let row = held.On(appearance, target)
           select state.Assign(candidate with { Appearance = Some(row.Appearance) }, row.Target, row.Placement);

    private static IO<Unit> Settled(StudioState state, IO<Unit> assigned)
        => Commits.Commit(state.Document, "Set Out the Bond", assigned) >> state.Bring(static bench => bench with { SettingOut = None, Beside = None });

    // --- [PICKING]

    internal static IO<Unit> Sampled(StudioState state) => MainLoop.Turn >> Prompt.Of("Pick a surface whose material you want", new PointRequest()
        .OnFaces(hit => hit.Object.Document?.RuntimeSerialNumber == state.Document.RuntimeSerialNumber), picked => IO.lift(picked.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
        .Bind(hit => new SurfaceTarget(hit.Piece.Object.Id, hit.Face).Material(state.Document))
        .Bind(material => StudioState.Picked(state.Document, material))).Ask(state.Document);

    private static IO<Unit> Picked(StudioState state, bool face) {
        TextureMappingType shape = (state.HasMaps, state.Bench.Shape, face) switch {
            (false, _, _) => TextureMappingType.None,
            (_, TextureMappingType.OcsMapping, true) => TextureMappingType.BoxMapping,
            _ => state.Bench.Shape,
        };
        bool Accept(FaceHit hit) => SurfaceTarget.Accepts(hit.Object) && hit.Object.Document?.RuntimeSerialNumber == state.Document.RuntimeSerialNumber
            && (!face || (hit.Piece.Within.IsEmpty && SurfaceTarget.IsFace(hit.Face))) && (shape is TextureMappingType.None || (hit.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None);

        MaterialTarget On(FaceHit hit) => new MaterialTarget.Surfaces(shape is TextureMappingType.MeshMappingPrimitive && state.Selected.Exists(row => row.Target.Object == hit.Object.Id)
            ? state.Selected.Map(static row => row.Target).Strict() : [new SurfaceTarget(hit.Object.Id, face ? hit.Face : ComponentIndex.Unset)]) {
            Faces = state.Bench.ReplacesFaces ? RenderMaterial.AssignToSubFaceChoices.Remove : RenderMaterial.AssignToSubFaceChoices.Keep,
        };

        MaterialPlacement At(FaceHit hit) => ((MaterialPlacement)(shape is TextureMappingType.MeshMappingPrimitive ? new UnfoldedPlacement() : new MappedPlacement(shape)) with {
            Frame = hit.Plane.IfNone(hit.Frame),
            Width = state.Appearance.Bind(static held => held.Repeat)
                || Some(Quantities.From(hit.Object.Geometry.GetBoundingBox(accurate: false).Diagonal.Length, state.Units.Length)),
        }).Aligned();

        IO<Unit> Show(Option<(MaterialTarget Target, MaterialPlacement Placement)> at) => state.Bring(bench => bench with { Pointed = at });

        return (from turn in MainLoop.Turn
                from picked in Prompt.Of(face ? "Pick a face for the material" : "Pick an object for the material", new PointRequest {
                    Handlers = [PointHandler.MouseMove(move => Show(move.Face.Filter(Accept).Map(hit => (On(hit), At(hit)))))],
                }.OnFaces(Accept).Previewed(move => move.Face.Filter(Accept).Map(hit => At(hit).Outline(state.Units)).IfNone(Widget.Empty))).Ask(state.Document)
                from hit in IO.lift(() => picked.Face.Filter(Accept).ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                from placement in Sized(state, At(hit), next => Show(Some((On(hit), next))))
                from placed in state.Assign(On(hit), Some(placement))
                select unit).Ensuring(Show(None)).OnMainThread;
    }

    private static IO<MaterialPlacement> Sized(StudioState state, MaterialPlacement start, Func<MaterialPlacement, IO<Unit>> show) {
        Option<MaterialPlacement> To(Point3d point) => start.Spanning(point, state.Units.Length, state.Units.Tolerances.Absolute);
        return (state.Bench.SizesAtPick && start.IsMeasured) switch {
            true => Prompt.Of("Pick the far end of one repeat, or press Enter for the current size", new PointRequest {
                Base = Some(start.Frame.Origin),
                Default = start.Width.Map(width => start.Frame.PointAt(Quantities.As(width, state.Units.Length), 0d)),
                Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnPlane(start.Frame)), ProjectsSnaps = true },
                Handlers = [PointHandler.MouseMove(move => To(move.At).Map(show).IfNone(unitIO))],
            }.Previewed(move => To(move.At).Map(placement => placement.Outline(state.Units)).IfNone(Widget.Empty)), pick => IO.lift(() => To(pick.Point).ToFin(Fault.Of(RhinoReason.OutOfRange, pick.Point)))).Ask(state.Document),
            false => IO.pure(start),
        };
    }
}
