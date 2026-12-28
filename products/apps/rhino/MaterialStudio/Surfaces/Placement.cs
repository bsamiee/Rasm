using System.Globalization;
using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using NetTopologySuite.Geometries;
using NetTopologySuite.Triangulate.Polygon;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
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
            Detents = held.Uprights(Numbers(state, held)).Map(line => new Detent(Meters(held, line.At), line.Name)).Strict(),
        });

    private static readonly Field<StudioState, double> s_up = Start("First course up", static held => held.Up, static (held, at) => held with { Up = at },
        static (state, held) => Within(held, 0d, held.Height) with {
            Detents = held.Ledges.Map(ledge => ledge.Below
                ? new Detent(Meters(held, ledge.At - Numbers(state, held).Map(static bond => bond.Brick.Height).IfNone(0d)), $"Course ends at {state.Units.Format(ledge.At)}")
                : new Detent(Meters(held, ledge.At), $"Course starts at {state.Units.Format(ledge.At)}")).Strict(),
        });

    private static readonly Field<StudioState, double> s_return = Start("Shift at a corner", static held => held.Return, static (held, at) => held with { Return = at },
        static (state, held) => Numbers(state, held).Map(bond => Within(held, -bond.Joint.Beside, double.Max(bond.Brick.Length, held.Return)) with {
            Detents = [new Detent(Meters(held, -bond.Joint.Beside), "Bricks meet at the corner"), new Detent(0d, "Straight on"), new Detent(Meters(held, bond.Half), "Half a brick")],
        }).IfNone(Scale.Length)) with {
        Shown = static state => state.Bench.SettingOut.Exists(static held => held.Faces.Count > 1),
        Help = "Half a brick lets the end of each corner brick show as a header on the next wall.",
    };

    private static readonly Field<StudioState, double> s_bed = Row.Of<StudioState, double>("Bed joint", static state => Beds(state).Bind(static bed => bed.Joint.Read(bed.Finish.Design)),
        static (state, width) => Beds(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(UnitLayout.Above))).Bind(bed => bed.Joint.Written(bed.Finish.Design, width).Map(design => {
            double closing = bed.Bond.Closing(width / bed.Held.PerUnit(bed.Finish));
            return state.With(bed.Finish with {
                Design = design,
                Placed = Some(Quantities.From(closing, bed.Held.Units)),
                MappedScale = bed.Finish.IsMapped ? bed.Finish.MappedScale * closing / Quantities.As(bed.Finish.Width, bed.Held.Units) : bed.Finish.MappedScale,
            });
        })),
        static state => new Domain<double>.Measured(Beds(state).Map(bed => bed.Joint.Measure(bed.Finish.Design).IfNone(Scale.Length) with {
            Detents = bed.Held.Ledges.Choose(ledge => bed.Held.Fitted(bed.Bond, ledge).Map(fit => new Detent(Meters(bed.Held, fit.Joint) / bed.Finish.Scale,
                $"{fit.Count} courses {(ledge.Below ? "to" : "under")} {state.Units.Format(ledge.At)}"))).Strict(),
        }).IfNone(Scale.Length))) with {
        Shown = static state => Beds(state).IsSome,
        Help = "Changes the material everywhere it is used, and the size of its repeat, so every course is as high as you set it. Widths that bring whole courses to a sill or a head are marked.",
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

    private const int Fine = 256;

    private static Option<LaidBond> Numbers(StudioState state, SettingOut held) => state.Shown.Finish.Bind(held.Nearest);

    private static Option<(SettingOut Held, LaidBond Bond, MaterialFinish Finish, Property<MaterialDesign, double> Joint)> Beds(StudioState state)
        => from held in state.Bench.SettingOut
           from finish in state.Finish
           from bond in held.Nearest(finish)
           from layout in UnitLayout.Of(finish.Design).Last
           select (held, bond, finish, layout.Above.Member);

    private static IO<Fin<LaidBond>> Bonded(StudioState state, MaterialFinish finish)
        => LaidBond.Read(finish, state.Units.Length).OffMainThread.Map(static bond => Fin.Succ(bond)) | @catch(static error => IO.pure(Fin.Fail<LaidBond>(error)));

    private static Option<MaterialFinish> Worn(StudioState state)
        => state.Selected.Head.Bind(static row => row.Material).Bind(id => state.Materials.Find(entry => entry.Id == id)).Bind(static entry => entry.Finish)
            .Filter(static finish => finish.IsMapped);

    private static IO<Option<SettingOut>> Read(StudioState state)
        => from worn in Worn(state).Traverse(finish => Bonded(state, finish).Map(bond => (Finish: finish, Bond: bond))).As()
           from found in SettingOut.Read(state.Document, state.Units, state.Targets, worn)
           select found;

    internal static IO<Option<SettingOut>> Existing(StudioState state) => Worn(state).IsSome ? Read(state) : IO.pure(Option<SettingOut>.None);

    internal static IO<LaidSurface> Surface(StudioState state, MaterialFinish finish, Seq<ReachedSurface> reached, Option<UnitsNet.Length> detail = default) {
        Option<SettingOut> set = state.Bench.SettingOut.Filter(held => held.Bonds.Find((finish.Design, finish.Formed)).ForAll(static bond => bond.IsSucc));
        (Seq<ReachedSurface> covered, Seq<ReachedSurface> others) = reached.Partition(surface => set.Exists(held => held.Covers(surface)));
        return from started in set.Filter(_ => !covered.IsEmpty).Traverse(held => Started(held).Map(surface => surface with {
            Faces = surface.Faces.Filter(face => covered.Exists(row => row.Placed.Object.Id == face.Wall && (row.Faces.IsEmpty || !face.Face.Target.Face.IsSet || row.Faces.Contains(face.Face.Target.Face)))).Strict(),
        })).As()
               from worn in others.MapM(surface => (LaidSurface.Worn(state.Document, state.Units, finish, surface, detail).Map(static read => Some(read))
                   | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<LaidSurface>.None))).Map(read => (Surface: surface, Read: read)))
               let unworn = worn.Filter(static row => row.Read.IsNone).Map(static row => row.Surface).Strict()
               let bare = unworn.Filter(static surface => surface.Placed.Within.IsEmpty).Bind(static surface => WallFace.Targets(surface)).Strict()
               from usual in bare.IsEmpty ? IO.pure(LaidSurface.Empty)
                   : SettingOut.Read(state.Document, state.Units, bare).Bind(found => found.Traverse(Started).As()).Map(found => found.IfNone(new LaidSurface([], [], bare.Count)))
               select worn.Choose(static row => row.Read).Fold(started.IfNone(LaidSurface.Empty) + usual + new LaidSurface([], [], unworn.Count(static surface => !surface.Placed.Within.IsEmpty)), static (held, next) => held + next);

        IO<LaidSurface> Started(SettingOut held) => LaidBond.Read(finish, held.Units).OffMainThread.Map(bond => held.Placed(finish, bond));
    }

    internal static IO<LaidRun> Laid(StudioState state, MaterialFinish finish, Seq<ReachedSurface> reached, Option<UnitsNet.Length> detail = default)
        => Surface(state, finish, reached, Some(detail.IfNone(() => finish.Width / Fine))).Bind(surface => LaidRun.Read(finish, surface));

    private static string Counted(StudioState state, SettingOut held)
        => state.Shown.Finish.Match(
            Some: finish => held.Bonds.Find((finish.Design, finish.Formed)).Map(bond => bond.Match(
                Succ: _ => held.Counted.Filter(count => count.At == held.At(finish)).Map(count => Summed(state, count.Run)).IfNone("Counting the bricks."),
                Fail: refusal => state.Unformed.IfNone(() => UnitLayout.Of(finish.Design).Exists(static layout => layout.IsTurned)
                    ? "This pattern lies at an angle, so it has no level courses to set out." : refusal.Message))).IfNone("Reading the bricks from the material."),
            None: static () => "Only a material with a design has bricks to count.");

    private static string Summed(StudioState state, LaidRun run)
        => (run.Cuts.IsEmpty ? LocalText.Write("{whole, number} whole, none cut. {bought, number} to buy.", ("whole", run.Whole), ("bought", run.Bought))
                : LocalText.Write("{whole, number} whole, {cut, number} cut, {short, number} of them shorter than half a brick. The shortest is {least}. {bought, number} to buy.",
                    ("whole", run.Whole), ("cut", run.Cuts.Count), ("short", run.Cuts.Count(run.IsShort)), ("least", state.Units.Format(run.Narrowest)), ("bought", run.Bought)))
            + LaidSurface.Told(run.Left, "a bond is set out on flat faces alone");

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            StudioTools.Note(nameof(StudioState.Stretched), static state => Some(LocalText.Write(
                "{count, plural, one {One wall was} other {{count, number} walls were}} cut where Material Studio was not running, and the pattern is stretched over the new faces.", ("count", state.Stretched.Count)))),
            Row.Run<StudioState>("Lay the New Faces", static state => UnfoldedPlacement.Renew(state.Document, "Lay the New Faces", state.Stretched).Map(static _ => unit)) with {
                Help = "The pattern runs on from the faces that stand, and those keep theirs.",
                Emphasis = Emphasis.Primary,
            },
            Row.Run<StudioState>("Select These Walls", static state => new MaterialTarget.Surfaces(state.Stretched.Map(SurfaceTarget.Whole).Strict()).Select(state.Document).Map(static _ => unit))) {
            Name = "Cut elsewhere", Shown = static state => !state.Stretched.IsEmpty,
        },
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
            Row.Each<StudioState, (string Name, double Along, double Narrowest, int Bought)>("Starts", static state => state.Bench.SettingOut.Bind(static held => held.Counted).Map(static count => count.Starts)) with {
                Ordered = false,
                Removable = false,
                Shown = static state => state.Bench.SettingOut.Exists(static held => held.Counted.IsSome),
                Identity = Some<Func<(string Name, double Along, double Narrowest, int Bought), Key>>(static start => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{start.Name} {start.Along:R}"))),
                Face = static (state, start) => new Item<(string Name, double Along, double Narrowest, int Bought)>(start.Name) {
                    Note = Some(double.IsFinite(start.Narrowest)
                        ? LocalText.Write("Narrowest cut {least}, {bought, number} to buy", ("least", state.Units.Format(start.Narrowest)), ("bought", start.Bought))
                        : LocalText.Write("Nothing cut, {bought, number} to buy", ("bought", start.Bought))),
                },
                Activated = Some<Func<StudioState, (string Name, double Along, double Narrowest, int Bought), IO<Unit>>>(static (state, start) => state.Bring(bench => bench with {
                    SettingOut = bench.SettingOut.Map(held => held with { Along = start.Along }),
                })),
                Help = "Starts that meet a corner, a jamb or the middle of a pier. The one with the longest cuts comes first.",
            },
            Row.Run<StudioState>("Cancel Setting Out", static state => state.Bring(static bench => bench.Laid)) with {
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
            Row.Run<StudioState>("Pick an Object", static state => Picked(state, face: false))) { Name = "Place by picking", Shown = static state => state.Appearance.IsSome },
        new Group<StudioState>(
            Row.Of(static (StudioState state) => state.Bench.ReplacesFaces) with {
                Name = "Replace per-face materials",
                Help = "When whole objects take the material, clear the materials set on their faces.",
            },
            Row.Run<StudioState>("Current Layer", static state => Layers.Table.Current(state.Document).Bind(layer =>
                state.Assign(state.Shown, new MaterialTarget.ByLayer(new ComponentRef<Layer>(layer.Id))))) with {
                Help = "Objects that take their material from the layer follow.",
            },
            Row.Run<StudioState>("Ground Plane", static state => state.Assign(state.Shown, new MaterialTarget.Ground())),
            Row.Run<StudioState>("Displace Object Mesh", static state => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                .Map(finish => finish.Displace(state.Document, state.Selected.Map(static row => row.Target.Object).Distinct().Strict()))) with {
                Shown = static state => state.Finish.Exists(static finish => !finish.Displacement) && !state.Selected.IsEmpty
                    && state.Selected.ForAll(static row => !row.Target.Face.IsSet),
                Help = "Apply the height map to whole objects, in every display mode.",
            },
            Row.Run<StudioState>("Assign a Baked Copy", MaterialFiles.BakedCopy) with {
                Shown = static state => state.Finish.IsSome && !state.Selected.IsEmpty,
                Help = "A Physically Based material that keeps its source design.",
            },
            Row.Run<StudioState>("Texture Mapping in Rhino", static state => new HostPanel(Rhino.UI.PanelIds.ObjectProperties).Show(state.Document)) with {
                Shown = static state => !state.Selected.IsEmpty,
            }) { Name = "Elsewhere", Shown = static state => state.Appearance.IsSome },
    ];

    // --- [HANDLES]

    internal static Widget Model(WidgetState<StudioState> state)
        => state.Value.Bench.Original || !state.Session.Shows(StudioTools.Place)
            ? Widget.Empty
            : state.Value.Bench.SettingOut.Match(Some: held => Starting(state, held), None: () => Repeating(state));

    private static Widget Starting(WidgetState<StudioState> state, SettingOut held) {
        StudioState studio = state.Value;
        Plane at = held.Starting.Frame with { Origin = held.Point(held.Up) };
        Ray3d rise = new(held.Point(0d), at.YAxis);
        Handle along = Handles.Of(new PartMotion.Along(state.Of(s_along.Member), new Track(held.Course(held.Up), 0d, held.Reach)) { FollowsTangent = true })
            .Arrowed(new Plane(Point3d.Origin, Vector3d.XAxis), 20d);
        Handle up = Handles.Along(state.Of(s_up.Member), rise).Arrowed(new Plane(rise.Position, rise.Direction), 20d);
        Seq<Widget> parts = [
            along, up,
            .. Beds(studio).Map(bed => Bedded(state, held, bed.Bond, bed.Finish.Scale)).ToSeq(),
            .. Numbers(studio, held).Map<Widget>(bond => new WidgetPart(new Primitive.Path(at.Origin, at.PointAt(bond.Brick.Length, 0d),
                at.PointAt(bond.Brick.Length, bond.Brick.Height), at.PointAt(0d, bond.Brick.Height)) { Closed = true }) { Role = WidgetRole.Line }).ToSeq(),
            .. (from finish in studio.Shown.Finish
                from bond in held.Bond(finish)
                select Widget.Deferred((held.At(finish), held.Targets, state.Held), Cuts(studio, held, finish, bond, state.Held), requiredForPresentation: false)).ToSeq(),
            .. state.Held ? [] : (studio.Shown.Finish.ToSeq() + studio.Rival.Bind(static other => other.Finish).ToSeq()).Filter(finish => !held.Bonds.ContainsKey((finish.Design, finish.Formed))).Map(finish =>
                Widget.Deferred((finish.Design, finish.Formed), Bonded(studio, finish).Bind(bond => Set(studio, now => now.With(finish, bond))).Map(static _ => Widget.Empty), requiredForPresentation: false)),
        ];
        return Monoid.combine(parts);
    }

    private static IO<Unit> Set(StudioState state, Func<SettingOut, SettingOut> change) => state.Bring(bench => bench with { SettingOut = bench.SettingOut.Map(change) });

    private static Widget Bedded(WidgetState<StudioState> state, SettingOut held, LaidBond bond, double scale) {
        Bound<double> bed = state.Of(s_bed.Member);
        double pitch = bond.Brick.Height + bed.Value.Map(width => Quantities.As(UnitsNet.Length.FromMeters(Quantities.Exact(width * scale)), held.Units)).IfNone(bond.Joint.Above);
        Option<Widget> handle = held.Sill(bond).Map(sill => (sill.Count, Foot: new Ray3d(held.Point(held.Up + sill.Count * bond.Brick.Height), held.Starting.Frame.YAxis)))
            .Map<Widget>(row => Handles.Along(bed, row.Foot, row.Count * scale).Arrowed(new Plane(row.Foot.Position, row.Foot.Direction), 6d, 18d));
        Seq<Primitive> courses = state.Holds(s_bed.Member) ? held.Faces.Bind(face => face.Courses(held.Up, pitch)).Strict() : [];
        return handle.IfNone(Widget.Empty) + (courses.IsEmpty ? Widget.Empty : new WidgetPart(courses) { Role = WidgetRole.Preview });
    }

    private static IO<Widget> Cuts(StudioState state, SettingOut held, MaterialFinish finish, LaidBond bond, bool dragged)
        => from run in held.Laid(finish, bond).OffMainThread
           from starts in dragged ? IO.pure(Seq<(string Name, double Along, double Narrowest, int Bought)>())
               : held.Counted.Filter(count => count.At with { Along = held.Along } == held.At(finish)).Map(static count => IO.pure(count.Starts))
                   .IfNone(() => held.Starts(finish, bond).OffMainThread)
           from kept in unless(dragged, Set(state, now => now with { Counted = Some(new LaidCount(held.At(finish), run, starts)) })).As()
           select Shaded(state, held, run);

    private static Widget Shaded(StudioState state, SettingOut held, LaidRun run) {
        (Seq<CutPiece> small, Seq<CutPiece> longer) = run.Cuts.Partition(run.IsShort);
        return Filled(longer, WidgetStyleSheet.Ink, 0.28d) + Filled(small, WidgetStyleSheet.Refused, 0.7d) + (run.Cuts.IsEmpty ? Widget.Empty
            : new WidgetPart(new Primitive.Label($"Narrowest cut {state.Units.Format(run.Narrowest)}", held.Point(held.Up)) { Places = LabelPlace.Beside }) { Role = WidgetRole.Readout });

        Widget Filled(Seq<CutPiece> cuts, ColorBinding color, double alpha) {
            Seq<Point3d> corners = cuts.Bind(cut => {
                Seq<LinearRing> rings = cut.Piece.Outline.Flattened(double.Max(cut.Face.Slack, run.Joint / 4d))
                    .Map(static ring => GeometryFactory.Default.CreateLinearRing([.. ring.Map(static at => new Coordinate(at.Real, at.Imaginary))])).Strict();
                Geometry parts = PolygonTriangulator.Triangulate(GeometryFactory.Default.CreatePolygon(rings[0], [.. rings.Tail]));
                return toSeq(Range(0, parts.NumGeometries)).Bind(part => toSeq(parts.GetGeometryN(part).Coordinates.Take(3)))
                    .Map(corner => cut.Face.Standing * new Point3d(corner.X, corner.Y, -run.Joint / 8d));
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
           from mine in Laid(state, held, state.Shown, held.Walls(state.Beside))
           from theirs in state.Beside.Bind(wall => state.Rival.Map(other => (Other: other, Wall: wall))).Traverse(row => Laid(state, held, row.Other, Some(row.Wall))).As()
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
        => Commits.Commit(state.Document, "Set Out the Bond", assigned) >> state.Bring(static bench => bench.Laid);

    // --- [PICKING]

    internal static bool Takes(FaceHit hit, bool face)
        => SurfaceTarget.Accepts(hit.Object) && (!face || (hit.Piece.Within.IsEmpty && SurfaceTarget.IsFace(hit.Face)));

    internal static IO<Unit> Asked(StudioState state, string prompt, Func<FaceHit, bool> accepts, Func<FaceHit, IO<Unit>> picked)
        => StudioPanel.Interface.Prompted(state.Document, Prompt.Of(prompt, new PointRequest().OnFaces(accepts),
            pick => IO.lift(pick.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit)))).Bind(picked)).Ask(state.Document));

    internal static IO<Unit> Sampled(StudioState state, string prompt, Func<RenderMaterial, IO<Unit>> picked)
        => Asked(state, prompt, static _ => true, hit => new SurfaceTarget(hit.Piece.Object.Id, hit.Face).Material(state.Document).Bind(picked));

    private static IO<Unit> Picked(StudioState state, bool face) {
        TextureMappingType shape = (state.HasMaps, state.Bench.Shape, face) switch {
            (false, _, _) => TextureMappingType.None,
            (_, TextureMappingType.OcsMapping, true) => TextureMappingType.BoxMapping,
            _ => state.Bench.Shape,
        };
        bool Accept(FaceHit hit) => Takes(hit, face) && (shape is TextureMappingType.None || (hit.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None);

        (Reach Reach, MaterialTarget Target) On(FaceHit hit)
            => shape is TextureMappingType.MeshMappingPrimitive && state.Selected.Exists(row => row.Target.Object == hit.Object.Id)
                ? (state.Reach, new MaterialTarget.Surfaces(state.Targets) { Faces = state.Bench.Faces })
                : (face ? Reach.Faces : hit.Piece.Within.IsEmpty ? Reach.Objects : Reach.Block,
                    new MaterialTarget.Surfaces(new SurfaceTarget(hit.Object.Id, face ? hit.Face : ComponentIndex.Unset)) { Faces = state.Bench.Faces });

        MaterialPlacement At(FaceHit hit) => ((MaterialPlacement)(shape is TextureMappingType.MeshMappingPrimitive ? new UnfoldedPlacement() : new MappedPlacement(shape)) with {
            Frame = hit.Plane.IfNone(hit.Frame),
            Width = state.Appearance.Bind(static held => held.Repeat)
                || Some(Quantities.From(hit.Object.Geometry.GetBoundingBox(accurate: false).Diagonal.Length, state.Units.Length)),
        }).Aligned();

        IO<Unit> Show(FaceHit hit, MaterialPlacement placement) {
            (Reach reach, MaterialTarget target) = On(hit);
            return state.Bring(bench => bench with { Aimed = Some((reach, target, Some(placement))) });
        }

        IO<Unit> rested = state.Bring(static bench => bench with { Aimed = None });
        return StudioPanel.Interface.Prompted(state.Document,
            from picked in Prompt.Of(face ? "Pick a face for the material" : "Pick an object for the material", new PointRequest().OnFaces(Accept)
                .OnMouseMove((PointPick pick) => pick.Face.Match(Some: hit => Show(hit, At(hit)), None: () => rested))
                .Previewed(pick => pick.Face.Map(hit => At(hit).Outline(state.Units)).IfNone(Widget.Empty))).Ask(state.Document)
            from hit in IO.lift(picked.Face.ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
            from placement in Sized(state, At(hit), next => Show(hit, next))
            from placed in state.Assign(state.Shown, On(hit).Target, Some(placement))
            select unit).Ensuring(rested).OnMainThread;
    }

    private static IO<MaterialPlacement> Sized(StudioState state, MaterialPlacement start, Func<MaterialPlacement, IO<Unit>> show) {
        Option<MaterialPlacement> To(Point3d point) => start.Spanning(point, state.Units.Length, state.Units.Tolerances.Absolute);
        return (state.Bench.SizesAtPick && start.IsMeasured) switch {
            true => Prompt.Of("Pick the far end of one repeat, or press Enter for the current size", new PointRequest {
                Base = Some(start.Frame.Origin),
                Default = start.Width.Map(width => start.Frame.PointAt(Quantities.As(width, state.Units.Length), 0d)),
                Guide = new Guide { Constraint = Some<GuideConstraint>(start.Frame), ProjectsSnaps = true },
            }.OnMouseMove((PointPick pick) => To(pick.Point).Map(show).IfNone(unitIO)).Previewed(pick => To(pick.Point).Map(placement => placement.Outline(state.Units)).IfNone(Widget.Empty)), pick => IO.lift(() => To(pick.Point).ToFin(Fault.Of(RhinoReason.OutOfRange, pick.Point)))).Ask(state.Document),
            false => IO.pure(start),
        };
    }
}
