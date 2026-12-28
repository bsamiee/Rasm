using MaterialStudio.Editing;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Repairs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Repairing : IDomains<Repairing> {
    private static readonly Scale s_width = Scale.Length.Above(0.001d) with { Usual = Some((0.01d, 1d)) };
    private static readonly Scale s_thickness = Scale.Length.Within(0d, 0.1d) with { Usual = Some((0d, 0.02d)) };

    public static Seq<DomainRule<Repairing>> Domains { get; } = [
        DomainRule.Of(static (Repairing repair) => repair.Width, static _ => s_width),
        DomainRule.Of(static (Repairing repair) => repair.Thickness, static _ => s_thickness),
    ];

    public RepairKind Kind { get; init; } = RepairKind.Repoint;
    public double Width { get; init; } = 0.1;
    public double Thickness { get; init; } = 0.004;
    public bool WholeBricks { get; init; } = true;
    public bool Straight { get; init; }
    public bool Erases { get; init; }
    internal Option<double> Year { get; init; }
    internal Option<Guid> Material { get; init; }
    internal Option<Guid> Chosen { get; init; }
}

internal sealed record WallRepairs(PlacedObject Placed, PaintedStrokes Strokes);

internal sealed class RepairBrush {
    private readonly Atom<Seq<WallRepairs>> _shown = Atom(Seq<WallRepairs>());
    private readonly Ref<Option<Owned<Unit>>> _tool = Ref(Option<Owned<Unit>>.None);

    private static RepairBrush Of(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(RepairBrush), static _ => new RepairBrush());

    // --- [DOCUMENT]

    internal static IO<Seq<WallRepairs>> Read(StudioState state, Func<MaterialTarget, IO<Seq<ReachedSurface>>> reached)
        => (from finish in state.Finish.Filter(static held => !RepairEvent.Of(held.Design).IsEmpty) from entry in state.Stored select entry).Match(
            Some: entry => reached(new MaterialTarget.Uses(entry.Id)).Bind(static rows => PaintedStrokes.Record.Read(toSeq(rows.Map(static row => row.Placed).DistinctBy(static placed => placed.Path)).Strict()))
                .Map(static rows => rows.Filter(static row => row.Kept.IsSome).Map(static row => new WallRepairs(row.Placed, new PaintedStrokes(row.Value))).Strict()),
            None: static () => IO.pure(Seq<WallRepairs>()));

    private static IO<Seq<ReachedSurface>> Walls(StudioState state)
        => IO.lift(state.Stored.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))).Bind(entry => new MaterialTarget.Uses(entry.Id).Reached(state.Document));

    private static IO<Seq<ReachedSurface>> Shared(StudioState state, Seq<PlacedObject> painted)
        => painted.IsEmpty || DesignMaterial.Forming.IsFail ? IO.pure(Seq<ReachedSurface>())
            : Walls(state).Bind(rows => rows.Filter(row => row.Placed.Within.IsEmpty && painted.Exists(placed => placed.Path == row.Placed.Path)).Strict()
                .FilterM(row => new SurfaceTarget(row.Placed.Object.Id, row.Faces.Head.IfNone(ComponentIndex.Unset)).Material(state.Document).Map(static worn => worn is DesignMaterial))).Bracket();

    internal static IO<Unit> Write(StudioState state, string label, Seq<WallRepairs> later, IO<Unit> written) {
        (HashMap<Seq<Guid>, PaintedStrokes> before, HashMap<Seq<Guid>, PaintedStrokes> after) = (ByPath(state.Painted), ByPath(later));
        Seq<PlacedObject> changed = toSeq((state.Painted + later).Map(static row => row.Placed).DistinctBy(static placed => placed.Path)).Filter(placed => before.Find(placed.Path) != after.Find(placed.Path)).Strict();
        IO<Unit> edit = written >> PaintedStrokes.Edit(state.Document, changed, (placed, held) => {
            HashSet<Guid> replaced = toHashSet(Rows(before, placed).Map(static row => row.Stroke.Id));
            return new PaintedStrokes((held.Rows.Filter(row => !replaced.Contains(row.Stroke.Id)) + Rows(after, placed)).Strict());
        }).Map(static _ => unit);
        IO<Unit> alone = Commits.Commit(state.Document, label, edit);
        IO<Seq<ReachedSurface>> unformed = Shared(state, changed.Filter(placed => !Rows(after, placed).IsEmpty).Strict());
        return unformed.Bind(shared => shared.IsEmpty ? alone
            : +(Building.Forming.Assign(state.Document, shared, (label, edit)).Map(static _ => unit)
                | @catch(static error => !error.IsCancellation, error => unformed.Bind(left => unless(left.IsEmpty, alone).As()).Map(_ => Session.Failed(error, nameof(ObjectForming))))));

        static HashMap<Seq<Guid>, PaintedStrokes> ByPath(Seq<WallRepairs> rows) => toHashMap(rows.Map(static row => (row.Placed.Path, row.Strokes)));

        static Seq<PaintedStroke> Rows(HashMap<Seq<Guid>, PaintedStrokes> held, PlacedObject placed) => held.Find(placed.Path).ToSeq().Bind(static strokes => strokes.Rows);
    }

    // --- [CHANGES]

    private static StudioState With(StudioState state, Func<Repairing, Repairing> change) => state with { Bench = state.Bench with { Repair = change(state.Bench.Repair) } };

    private static double Year(StudioState state) => (state.Bench.Repair.Year || state.Finish.Map(static finish => RepairEvent.Present(finish.Design))).IfNone(0d);

    private static Seq<WallRepairs> Changed(StudioState state, Guid stroke, Func<PaintedStroke, Seq<PaintedStroke>> change)
        => state.Painted.Map(row => row with { Strokes = row.Strokes.Change(stroke, change) }).Strict();

    private static Seq<WallRepairs> Added(Seq<WallRepairs> walls, Seq<PlacedObject> on, PaintedStroke stroke)
        => walls.Map(row => on.Exists(placed => placed.Path == row.Placed.Path) ? row with { Strokes = row.Strokes.Add(stroke.Field, stroke.Stroke) } : row).Strict()
            + on.Filter(placed => !walls.Exists(row => row.Placed.Path == placed.Path)).Map(placed => new WallRepairs(placed, new PaintedStrokes([stroke]))).Strict();

    private static Option<PaintedStroke> Chosen(StudioState state)
        => state.Bench.Repair.Chosen.Bind(id => state.Painted.Bind(static row => row.Strokes.Rows).Find(row => row.Stroke.Id == id));

    private static Option<RepairEvent> Laying(StudioState state, PaintedStroke stroke)
        => state.Finish.Bind(finish => RepairEvent.Of(finish.Design).Find(held => string.Equals(held.Strokes, stroke.Field, StringComparison.Ordinal)));

    private static bool Alone(StudioState state, PaintedStroke stroke)
        => !state.Painted.Exists(row => row.Strokes.Rows.Exists(other => string.Equals(other.Field, stroke.Field, StringComparison.Ordinal) && other.Stroke.Id != stroke.Stroke.Id));

    internal static Fin<StudioState> Drawn(StudioState state, BrushStroke drawn)
        => drawn.Erases || state.Bench.Repair.Erases ? state with { Painted = state.Painted.Map(row => row with { Strokes = Rubbed(row.Strokes, drawn.Stroke) }).Strict() } : Laid(state, drawn);

    private static PaintedStrokes Rubbed(PaintedStrokes held, SurfaceStroke eraser) => new(held.Rows.Bind(row => row.Stroke.Erased(eraser).Map(part => row with { Stroke = part })).Strict());

    private static Fin<StudioState> Laid(StudioState state, BrushStroke drawn) {
        Repairing brush = state.Bench.Repair;
        return from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
               let coat = brush.Material.Bind(id => state.Materials.Find(entry => entry.Id == id)).Filter(_ => brush.Kind.TakesMaterial)
               from made in Fault.Unless(coat.IsSome || !brush.Kind.TakesMaterial, RhinoReason.Missing, brush.Kind.Title)
               from laying in RepairEvent.In(finish.Design, brush.Kind, new RepairPlan(finish.Design, coat.Map(static entry => entry.Name).IfNone(brush.Kind.Title), Year(state)) {
                   Material = coat.Bind(static entry => entry.Finish).Map(static held => held.Design),
                   Thickness = UnitsNet.Length.FromMeters(brush.Thickness), WholeBricks = brush.WholeBricks && brush.Kind.TakesBricks,
               })
               from designed in StudioState.Designed.Written(state, laying.Design)
               select With(designed with { Painted = Added(designed.Painted, drawn.On, new PaintedStroke(laying.Strokes, drawn.Stroke)) }, held => held with { Chosen = Some(drawn.Stroke.Id) });
    }

    private static Fin<StudioState> Deleted(StudioState state)
        => from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
           from stroke in Chosen(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(PaintedStroke)))
           from design in Laying(state, stroke).Filter(held => held.Dated.IsSome && Alone(state, stroke)).Match(Some: held => held.Removed(finish.Design), None: () => finish.Design)
           from designed in StudioState.Designed.Written(state, design)
           select designed with { Painted = Changed(designed, stroke.Stroke.Id, static _ => []) };

    private static Fin<StudioState> Redated(StudioState state, double year)
        => from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
           from stroke in Chosen(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(PaintedStroke)))
           from laying in Laying(state, stroke).ToFin(Fault.Of(RhinoReason.Missing, stroke.Field))
           from next in Alone(state, stroke) ? laying.At(finish.Design, year).Map(design => (Design: design, laying.Strokes))
               : laying.Again(finish.Design, new RepairPlan(finish.Design, laying.Name, year) {
                   Thickness = UnitsNet.Length.FromMeters(state.Bench.Repair.Thickness), WholeBricks = state.Bench.Repair.WholeBricks,
               })
           from designed in StudioState.Designed.Written(state, next.Design)
           select designed with { Painted = Changed(designed, stroke.Stroke.Id, held => Seq(held with { Field = next.Strokes })) };

    private static Fin<StudioState> Moved(StudioState state, FaceHit start, FaceHit end)
        => from stroke in Chosen(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(PaintedStroke)))
           from moved in stroke.Stroke.Transformed(Transform.PlaneToPlane(Upright(start.Frame), Upright(end.Frame)))
           select state with {
               Painted = start.Piece.Path == end.Piece.Path ? Changed(state, stroke.Stroke.Id, held => Seq(held with { Stroke = moved }))
                   : Added(Changed(state, stroke.Stroke.Id, static _ => []), [end.Piece], stroke with { Stroke = moved }),
           };

    private static Plane Upright(Plane frame) {
        Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, frame.Normal);
        return across.Length > RhinoMath.SqrtEpsilon ? new Plane(frame.Origin, across, Vector3d.CrossProduct(frame.Normal, across)) : new Plane(frame.Origin, Vector3d.XAxis, Vector3d.CrossProduct(frame.Normal, Vector3d.XAxis));
    }

    // --- [PAINTING]

    private static IO<Unit> Written(RhinoDoc doc, string label, Func<StudioState, Fin<StudioState>> change) => StudioState.Source(doc).Write(new Commit<StudioState>(label, change));

    private static IO<Seq<PlacedObject>> Pieces(StudioState state)
        => from rows in Walls(state)
           from worn in IO.lift(Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, state.Title))
           select toSeq(rows.Map(static row => row.Placed).DistinctBy(static placed => placed.Path)).Strict();

    private static IO<Unit> Paint(StudioState state)
        => MainLoop.Turn >> Pieces(state).Bind(pieces => {
            HashSet<Seq<Guid>> paths = toHashSet(pieces.Map(static placed => placed.Path));
            return new Stages<Repairing, Unit>(state.Bench.Repair, brush => Asked(state.Document, paths, brush)) {
                Properties = static _ => Property.Derived<Repairing>(),
                Changed = (held, commit) => IO.lift(commit.Change(held)).Bind(next => StudioState.Bring(state.Document, bench => bench with { Repair = next })
                    .Map(StageStep<Repairing, Unit> (_) => new StageStep<Repairing, Unit>.Next(next) { Undoable = false })),
            }.Ask(state.Document);
        }).OnMainThread;

    private static Prompt<StageStep<Repairing, Unit>> Asked(RhinoDoc doc, HashSet<Seq<Guid>> paths, Repairing brush)
        => Prompt.Of(brush.Erases ? "Rub out strokes, or press Enter when done" : "Paint the repair, or press Enter when done", new StrokeRequest(UnitsNet.Length.FromMeters(brush.Width)) {
            Accepts = hit => paths.Contains(hit.Piece.Path),
            Straight = brush.Straight,
            Resized = width => StudioState.Bring(doc, bench => bench with { Repair = bench.Repair with { Width = width.Meters.ToDouble() } }),
        }, drawn => Written(doc, drawn.Erases || brush.Erases ? "Erase Repair" : brush.Kind.Title, held => Drawn(held, drawn))
            .Map(StageStep<Repairing, Unit> (_) => new StageStep<Repairing, Unit>.Next(brush with { Width = drawn.Width.Meters.ToDouble() }) { Undoable = false })) with {
            Accepts = new() { Nothing = new NothingEntry<StageStep<Repairing, Unit>>(None, IO.pure<StageStep<Repairing, Unit>>(new StageStep<Repairing, Unit>.Done(unit))) },
        };

    private static IO<Unit> Along(StudioState state)
        => MainLoop.Turn >> (from pieces in Pieces(state)
                             from edges in Prompt.Of("Pick the edges or curves to follow", new ObjectRequest(ObjectType.Curve) { End = new SelectionEnd.OnEnter() }).Ask(state.Document)
                             from strokes in edges.MapM(edge => IO.lift(() => Conversions.Required(edge.Curve(), subject: edge.ObjectId).Bind(curve => SurfaceStroke.Along(
                                 Guid.CreateVersion7(), curve, Quantities.As(UnitsNet.Length.FromMeters(state.Bench.Repair.Width), state.Units.Length), state.Units.Tolerances))))
                             from laid in Written(state.Document, state.Bench.Repair.Kind.Title, held => strokes.FoldM(held, (next, stroke) =>
                                 Laid(next, new BrushStroke(stroke, pieces.Filter(placed => Touches(placed, stroke)).Strict(), UnitsNet.Length.FromMeters(held.Bench.Repair.Width), Erases: false))).As())
                             select laid).OnMainThread;

    private static bool Touches(PlacedObject placed, SurfaceStroke stroke) {
        BoundingBox box = placed.Object.Geometry.GetBoundingBox(placed.Placement);
        return stroke.Points.Exists(point => box.ClosestPoint(point.At).DistanceTo(point.At) <= point.Width / 2d);
    }

    private static IO<Unit> Move(StudioState state)
        => MainLoop.Turn >> (from pieces in Pieces(state)
                             let paths = toHashSet(pieces.Map(static placed => placed.Path))
                             from start in Prompt.Of("Point to move the stroke from", new PointRequest().OnFaces(hit => paths.Contains(hit.Piece.Path))).Ask(state.Document)
                             from end in Prompt.Of("Point to move it to", new PointRequest { Base = Some(start.Point) }.OnFaces(hit => paths.Contains(hit.Piece.Path))).Ask(state.Document)
                             from hits in IO.lift((start.Face, end.Face).Apply(static (first, last) => (First: first, Last: last)).As().ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                             from moved in Written(state.Document, "Move Repair", held => Moved(held, hits.First, hits.Last))
                             select moved).OnMainThread;

    // --- [CHOOSING]

    internal static IO<Unit> Show(RhinoDoc doc, bool open, Seq<WallRepairs> painted) {
        RepairBrush brush = Of(doc);
        bool picks = open && !painted.IsEmpty;
        return from shown in brush._shown.SwapIO(_ => picks ? painted : [])
               from held in brush._tool.ValueIO
               from changed in (picks, held.IsSome) switch {
                   (true, false) => Scopes.Replace(brush._tool, new SurfaceTool(hit => brush.At(hit).IsSome,
                       (hit, _) => StudioState.Bring(doc, bench => bench with { Repair = bench.Repair with { Chosen = brush.At(hit).Map(static row => row.Stroke.Id) } }))
                       .Hold(doc, StudioState.Bring(doc, static bench => bench with { Repair = bench.Repair with { Chosen = None } }))),
                   (false, true) => Scopes.Clear(brush._tool),
                   _ => unitIO,
               }
               select unit;
    }

    private Option<PaintedStroke> At(FaceHit hit) => _shown.Value.Find(row => row.Placed.Path == hit.Piece.Path).Bind(row => row.Strokes.At(hit.At));

    internal static Widget Outlined(WidgetState<StudioState> state)
        => state.Value.Bench.Original || !state.Session.Exists(static session => !session.Hidden && session.Panel != PanelState.Closed && session.Tool == StudioTools.Paint) ? Widget.Empty
            : Monoid.combine(toSeq(state.Value.Painted.Bind(static row => row.Strokes.Rows).DistinctBy(static row => row.Stroke.Id)).Map<Widget>(row => new WidgetPart(
                new Primitive.Geometry(row.Stroke.Strip(state.Value.Units.Tolerances.Absolute))) {
                Style = new WidgetStyle {
                    Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, state.Value.Bench.Repair.Chosen == Some(row.Stroke.Id) ? 0.45d : 0.15d), Width = Some<Scalar>(0d), Reveal = WidgetReveal.Always,
                },
            }).Strict());

    // --- [CONTROLS]

    private static Option<string> Unshown(StudioState state)
        => (state.Painted.IsEmpty, DesignMaterial.Forming.IsSucc, state.Painted.Exists(static row => !row.Placed.Within.IsEmpty)) switch {
            (true, _, _) or (false, true, false) => None,
            (false, false, _) => "Changed strokes show as outlines. The wall shows them once a Mac opens this model.",
            (false, true, true) => "Walls inside a block show their repairs as outlines.",
        };

    private static readonly Field<StudioState, double> s_year = Row.Of<StudioState, double>("Year", static state => Some(Year(state)),
        static (state, year) => With(state, held => held with { Year = Some(year) }), static _ => new Domain<double>.Measured(Scale.Free.Above(0d))) with {
        Help = "When the repair was made. The wall is as old as Age says, and a repair starts at that age until you set another year.",
    };

    private static readonly Command<StudioState>.Choose<MaterialEntry> s_material = Row.Choose<StudioState, MaterialEntry>("Material",
        static state => state.Materials.Filter(entry => entry.Finish.IsSome && state.Stored.ForAll(held => held.Id != entry.Id)).Strict(),
        static (state, entry) => With(state, held => held with { Material = Some(entry.Id) })) with {
        Face = static (_, entry) => new Item<MaterialEntry>(entry.Name),
        Identity = Some<Func<MaterialEntry, Key>>(static entry => entry.Key),
        Shown = static state => state.Bench.Repair.Kind.TakesMaterial,
        Help = "Any design in this model.",
    };

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            Row.Of(static (StudioState state) => state.Bench.Repair.Kind) with {
                Name = "Lay", Face = static (_, kind) => new Item<RepairKind>(kind.Title) { Note = kind.Help },
            },
            s_material,
            Row.Of(static (StudioState state) => state.Bench.Repair.Width) with { Name = "Width", Help = "[ and ] change it while you paint." },
            Row.Of(static (StudioState state) => state.Bench.Repair.Thickness) with { Name = "Thickness", Shown = static state => state.Bench.Repair.Kind.TakesMaterial },
            s_year,
            Row.Of(static (StudioState state) => state.Bench.Repair.WholeBricks) with {
                Name = "Whole bricks", Shown = static state => state.Bench.Repair.Kind.TakesBricks, Help = "Takes every brick the stroke touches, as a mason would.",
            },
            Row.Of(static (StudioState state) => state.Bench.Repair.Straight) with { Name = "Straight", Help = "Shift does the same while you paint." },
            Row.Of(static (StudioState state) => state.Bench.Repair.Erases) with { Name = "Eraser", Help = "The other end of a pen does the same.", Shown = static state => !state.Painted.IsEmpty },
            Row.Run<StudioState>("Paint", static state => Paint(state)) with { Emphasis = Emphasis.Primary, Help = "Each stroke is one undo. Press Enter when done." },
            Row.Run<StudioState>("Along an Edge", static state => Along(state)) with { Help = "Follows sills, corners or curves at the width of the brush." },
            Row.Show<StudioState>("Forming", static state => new View.Text(Unshown(state).IfNone("")) { Role = TypeRole.Note }) with {
                Shown = static state => Unshown(state).IsSome,
            }) { Name = "Repair" },
        new Group<StudioState>(
            Row.Show<StudioState>("Laid", static state => new View.Text(Chosen(state).Bind(stroke => Laying(state, stroke)).Map(static held => held.Name).IfNone("")) { Role = TypeRole.Body }),
            Row.Of<StudioState, double>("Stroke width", static state => Chosen(state).Map(stroke => Quantities.From(stroke.Stroke.Points.Map(static point => point.Width).Max(0d), state.Units.Length).Meters.ToDouble()),
                static (state, width) => Chosen(state).Map(stroke => state with {
                    Painted = Changed(state, stroke.Stroke.Id, held => Seq(held with {
                        Stroke = held.Stroke.Widened(Quantities.As(UnitsNet.Length.FromMeters(width), state.Units.Length) / held.Stroke.Points.Map(static point => point.Width).Max(0d)),
                    })),
                }).ToFin(Fault.Of(RhinoReason.Missing, nameof(PaintedStroke))), static _ => new Domain<double>.Measured(Scale.Length.Above(0.001d))),
            Row.Of<StudioState, double>("Made in year", static state => Chosen(state).Bind(stroke => Laying(state, stroke)).Bind(static held => held.Dated).Map(static dated => dated.Date), Redated,
                static _ => new Domain<double>.Measured(Scale.Free.Above(0d))),
            Row.Run<StudioState>("Move", static state => Move(state)),
            Row.Change<StudioState>("Join to the Nearest", static state => Joined(state)) with {
                Shown = static state => Chosen(state).Exists(stroke => !Alone(state, stroke)),
            },
            Row.Change<StudioState>("Delete Stroke", static state => Deleted(state))) {
            Name = "This stroke", Shown = static state => Chosen(state).IsSome,
        },
    ];

    private static Fin<StudioState> Joined(StudioState state)
        => from stroke in Chosen(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(PaintedStroke)))
           from other in toSeq(state.Painted.Bind(static row => row.Strokes.Rows).Filter(row => row.Field == stroke.Field && row.Stroke.Id != stroke.Stroke.Id)
               .OrderBy(row => stroke.Stroke.Points.Map(point => row.Stroke.Nearest(point.At).Past).Min(double.PositiveInfinity))).Head.ToFin(Fault.Of(RhinoReason.Missing, stroke.Field))
           let joined = stroke with { Stroke = stroke.Stroke.Joined(other.Stroke) }
           let on = state.Painted.Filter(row => row.Strokes.Rows.Exists(held => held.Stroke.Id == stroke.Stroke.Id || held.Stroke.Id == other.Stroke.Id)).Map(static row => row.Placed).Strict()
           let without = state with { Painted = Changed(state with { Painted = Changed(state, stroke.Stroke.Id, static _ => []) }, other.Stroke.Id, static _ => []) }
           select without with { Painted = Added(without.Painted, on, joined) };
}
