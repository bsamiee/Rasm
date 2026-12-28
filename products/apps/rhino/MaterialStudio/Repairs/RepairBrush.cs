using MaterialStudio.Editing;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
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

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class RepairBrush {
    private sealed record ChosenStroke(MaterialFinish Finish, PaintedStroke Row, Option<RepairEvent> Event, bool IsAlone) {
        internal Guid Id => Row.Stroke.Id;
        internal double Width => Row.Stroke.Points.Map(static point => point.Width).Max(0d);
    }

    // --- [READING]

    private static HashSet<string> Fields(StudioState state) => toHashSet((from entry in state.Stored from finish in state.Finish select RepairEvent.Of(finish.Design)).IfNone([]).Map(static held => held.Strokes));

    private static Seq<(PlacedObject Placed, PaintedStroke Row)> Painted(StudioState state) {
        HashSet<string> fields = Fields(state);
        return state.Walls.Bind(wall => wall.Overrides.Strokes.Filter(row => fields.Contains(row.Field)).Map(row => (wall.Placed, Row: row))).Strict();
    }

    private static Option<ChosenStroke> Chosen(StudioState state)
        => from id in state.Bench.Repair.Chosen
           from finish in state.Finish
           let painted = Painted(state)
           from held in painted.Find(row => row.Row.Stroke.Id == id)
           select new ChosenStroke(finish, held.Row, RepairEvent.Of(finish.Design).Find(laid => string.Equals(laid.Strokes, held.Row.Field, StringComparison.Ordinal)),
               !painted.Exists(other => string.Equals(other.Row.Field, held.Row.Field, StringComparison.Ordinal) && other.Row.Stroke.Id != id));

    private static Fin<StudioState> OnChosen(StudioState state, Func<ChosenStroke, Fin<StudioState>> change) => Chosen(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(PaintedStroke))).Bind(change);

    private static double Year(StudioState state) => (state.Bench.Repair.Year || state.Finish.Map(static finish => RepairEvent.Present(finish.Design))).IfNone(0d);

    // --- [CHANGES]

    private static StudioState With(StudioState state, Func<Repairing, Repairing> change) => state.With(bench => bench with { Repair = change(bench.Repair) });

    private static StudioState Changed(StudioState state, Guid stroke, Func<PaintedStroke, Seq<PaintedStroke>> change) => state.With((_, own) => own.Repaint(stroke, change), everywhere: true);

    private static StudioState Added(StudioState state, Seq<PlacedObject> walls, PaintedStroke stroke)
        => state.With((placed, own) => walls.Exists(wall => wall.Path == placed.Path) ? own.Paint(stroke.Field, stroke.Stroke) : own, everywhere: true);

    private static Fin<StudioState> Drawn(StudioState state, BrushStroke drawn) => drawn.Erases || state.Bench.Repair.Erases ? Rubbed(state, drawn) : Laid(state, drawn);

    private static Fin<StudioState> Rubbed(StudioState state, BrushStroke eraser) {
        HashSet<Guid> under = toHashSet(Painted(state).Filter(row => eraser.On.Exists(wall => wall.Path == row.Placed.Path)).Map(static row => row.Row.Stroke.Id));
        return Settled(state, state.With((_, own) => own with {
            Strokes = own.Strokes.Bind(row => under.Contains(row.Stroke.Id) ? row.Stroke.Erased(eraser.Stroke).Map(part => row with { Stroke = part }) : Seq(row)).Strict(),
        }, everywhere: true));
    }

    private static Fin<StudioState> Settled(StudioState state, StudioState next)
        => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Bind(finish => {
            HashSet<string> left = toHashSet(Painted(next).Map(static row => row.Row.Field));
            HashSet<string> gone = toHashSet(Painted(state).Map(static row => row.Row.Field).Filter(field => !left.Contains(field)));
            return RepairEvent.Of(finish.Design).Filter(held => held.Dated.IsSome && gone.Contains(held.Strokes)).FoldM(finish.Design, static (design, held) => held.Removed(design)).As()
                .Bind(design => StudioState.Designed.Written(next, design));
        });

    private static Option<MaterialEntry> Coat(StudioState state) => state.Bench.Repair.Material.Bind(id => state.Materials.Find(entry => entry.Id == id));

    private static Fin<Option<MaterialEntry>> Coated(StudioState state)
        => state.Bench.Repair.Kind.TakesMaterial ? Coat(state).Map(static entry => Some(entry)).ToFin(Fault.Of(RhinoReason.Missing, nameof(Repairing.Material))) : Option<MaterialEntry>.None;

    private static Fin<StudioState> Laid(StudioState state, BrushStroke drawn) {
        Repairing brush = state.Bench.Repair;
        return from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
               from coat in Coated(state)
               from laying in RepairEvent.In(finish.Design, brush.Kind, new RepairPlan(finish.Design, coat.Map(static entry => entry.Name).IfNone(brush.Kind.Title), Year(state)) {
                   Material = coat.Bind(static entry => entry.Finish.Map(held => (entry.Name, held.Design))),
                   Thickness = UnitsNet.Length.FromMeters(brush.Thickness), WholeBricks = brush.WholeBricks && brush.Kind.TakesBricks,
               })
               from designed in StudioState.Designed.Written(state, laying.Design)
               select With(Added(designed, drawn.On, new PaintedStroke(laying.Strokes, drawn.Stroke)), held => held with { Chosen = Some(drawn.Stroke.Id) });
    }

    private static Fin<StudioState> Deleted(StudioState state)
        => OnChosen(state, chosen => Settled(state, Changed(state, chosen.Id, static _ => [])));

    private static Fin<StudioState> Redated(StudioState state, double year)
        => OnChosen(state, chosen => from laying in chosen.Event.ToFin(Fault.Of(RhinoReason.Missing, chosen.Row.Field))
                                     from next in chosen.IsAlone ? laying.At(chosen.Finish.Design, year).Map(design => (Design: design, laying.Strokes))
                                         : laying.Again(chosen.Finish.Design, year)
                                     from designed in StudioState.Designed.Written(state, next.Design)
                                     select Changed(designed, chosen.Id, held => Seq(held with { Field = next.Strokes })));

    private static Fin<StudioState> Widened(StudioState state, double width)
        => OnChosen(state, chosen => Changed(state, chosen.Id, held => Seq(held with {
            Stroke = held.Stroke.Widened(Quantities.As(UnitsNet.Length.FromMeters(width), state.Units.Length) / chosen.Width),
        })));

    private static Fin<StudioState> Moved(StudioState state, FaceHit start, FaceHit end)
        => OnChosen(state, chosen => chosen.Row.Stroke.Transformed(Transform.PlaneToPlane(Upright(start.Frame), Upright(end.Frame))).Map(moved => start.Piece.Path == end.Piece.Path
            ? Changed(state, chosen.Id, held => Seq(held with { Stroke = moved }))
            : Added(Changed(state, chosen.Id, static _ => []), [end.Piece], chosen.Row with { Stroke = moved })));

    private static Fin<StudioState> Joined(StudioState state)
        => OnChosen(state, chosen => {
            Seq<(PlacedObject Placed, PaintedStroke Row)> alike = Painted(state).Filter(row => row.Row.Field == chosen.Row.Field).Strict();
            return toSeq(alike.Filter(row => row.Row.Stroke.Id != chosen.Id)
                    .OrderBy(row => chosen.Row.Stroke.Points.Map(point => row.Row.Stroke.Nearest(point.At).Past).Min(double.PositiveInfinity))).Head.ToFin(Fault.Of(RhinoReason.Missing, chosen.Row.Field))
                .Map(other => Added(Changed(Changed(state, chosen.Id, static _ => []), other.Row.Stroke.Id, static _ => []),
                    alike.Filter(row => row.Row.Stroke.Id == chosen.Id || row.Row.Stroke.Id == other.Row.Stroke.Id).Map(static row => row.Placed).Strict(),
                    chosen.Row with { Stroke = chosen.Row.Stroke.Joined(other.Row.Stroke) }));
        });

    private static Plane Upright(Plane frame) {
        Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, frame.Normal);
        return across.Length > RhinoMath.SqrtEpsilon ? new Plane(frame.Origin, across, Vector3d.CrossProduct(frame.Normal, across)) : new Plane(frame.Origin, Vector3d.XAxis, Vector3d.CrossProduct(frame.Normal, Vector3d.XAxis));
    }

    // --- [PAINTING]

    private static IO<Unit> Written(RhinoDoc doc, string label, Func<StudioState, Fin<StudioState>> change) => StudioState.Source(doc).Write(new Commit<StudioState>(label, change));

    private static IO<Seq<PlacedObject>> Pieces(StudioState state)
        => from rows in Building.Wearing(state).Map(static worn => worn.Filter(static row => row.Placed.Owner.IsSelectable(
               ignoreSelectionState: true, ignoreGripsState: false, ignoreLayerLocking: false, ignoreLayerVisibility: false)).Strict()).OnMainThread
           from worn in IO.lift(Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, state.Title))
           select toSeq(rows.Map(static row => row.Placed).DistinctBy(static placed => placed.Path)).Strict();

    private static IO<Unit> Paint(StudioState state)
        => StudioPanel.Interface.Prompted(state.Document, Pieces(state).Bind(pieces => {
            HashSet<Seq<Guid>> paths = toHashSet(pieces.Map(static placed => placed.Path));
            return new Stages<Repairing, Unit>(state.Bench.Repair, brush => Asked(state.Document, paths, brush)) {
                Properties = static _ => Property.Derived<Repairing>(),
                Undoable = Some<Func<Repairing, Repairing, bool>>(static (_, _) => false),
                Changed = (held, commit) => IO.lift(commit.Change(held)).Bind(next => StudioState.Bring(state.Document, bench => bench with { Repair = next })
                    .Map(_ => Next.Loop<Repairing, Unit>(next))),
            }.Ask(state.Document);
        }));

    private static Prompt<Next<Repairing, Unit>> Asked(RhinoDoc doc, HashSet<Seq<Guid>> paths, Repairing brush)
        => Prompt.Of(brush.Erases ? "Rub out strokes, or press Enter when done" : "Paint the repair, or press Enter when done", new StrokeRequest(UnitsNet.Length.FromMeters(brush.Width)) {
            Point = new PointRequest().OnFaces(hit => paths.Contains(hit.Piece.Path)),
            Straight = brush.Straight,
            Resized = width => StudioState.Bring(doc, bench => bench with { Repair = bench.Repair with { Width = width.Meters.ToDouble() } }),
        }, drawn => Written(doc, drawn.Erases || brush.Erases ? "Erase Repair" : brush.Kind.Title, held => Drawn(held, drawn))
            .Map(_ => Next.Loop<Repairing, Unit>(brush with { Width = drawn.Width.Meters.ToDouble() })))
            .OnEnter(IO.pure(Next.Done<Repairing, Unit>(unit)));

    private static IO<Unit> Along(StudioState state)
        => StudioPanel.Interface.Prompted(state.Document,
            from pieces in Pieces(state)
            from edges in Prompt.Of("Pick the edges or curves to follow", new ObjectRequest(ObjectType.Curve) { Maximum = None }).Ask(state.Document)
            from strokes in edges.MapM(edge => IO.lift(() => Conversions.Required(edge.Curve(), subject: edge.ObjectId).Bind(curve => SurfaceStroke.Along(
                Guid.CreateVersion7(), curve, Quantities.As(UnitsNet.Length.FromMeters(state.Bench.Repair.Width), state.Units.Length), state.Units.Tolerances))))
            from laid in Written(state.Document, state.Bench.Repair.Kind.Title, held => strokes.FoldM(held, (next, stroke) =>
                Laid(next, new BrushStroke(stroke, pieces.Filter(placed => Touches(placed, stroke)).Strict(), UnitsNet.Length.FromMeters(held.Bench.Repair.Width), Erases: false))).As())
            select laid);

    private static bool Touches(PlacedObject placed, SurfaceStroke stroke) {
        BoundingBox box = placed.Object.Geometry.GetBoundingBox(placed.Placement);
        return stroke.Points.Exists(point => box.ClosestPoint(point.At).DistanceTo(point.At) <= point.Width / 2d);
    }

    private static IO<Unit> Move(StudioState state)
        => StudioPanel.Interface.Prompted(state.Document,
            from pieces in Pieces(state)
            let paths = toHashSet(pieces.Map(static placed => placed.Path))
            from start in Prompt.Of("Point to move the stroke from", new PointRequest().OnFaces(hit => paths.Contains(hit.Piece.Path))).Ask(state.Document)
            from end in Prompt.Of("Point to move it to", new PointRequest { Base = Some(start.Point) }.OnFaces(hit => paths.Contains(hit.Piece.Path))).Ask(state.Document)
            from hits in IO.lift((start.Face, end.Face).Apply(static (first, last) => (First: first, Last: last)).As().ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
            from moved in Written(state.Document, "Move Repair", held => Moved(held, hits.First, hits.Last))
            select moved);

    // --- [WALL]

    internal static Widget Model(WidgetState<StudioState> state) {
        StudioState studio = state.Value;
        Seq<(PlacedObject Placed, PaintedStroke Row)> painted = !studio.Bench.Original && state.Session.Shows(StudioTools.Paint) ? Painted(studio) : [];
        return painted.IsEmpty ? Widget.Empty
            : Monoid.combine(toSeq(painted.Map(static row => row.Row).DistinctBy(static row => row.Stroke.Id)).Map<Widget>(row => new WidgetPart(
                new Primitive.Geometry(row.Stroke.Strip(studio.Units.Tolerances.Absolute))) {
                Style = new WidgetStyle {
                    Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, studio.Bench.Repair.Chosen == Some(row.Stroke.Id) ? 0.45d : 0.15d), Width = Some<Scalar>(0d), Reveal = WidgetReveal.Always,
                },
            }).Strict()) + studio.Picking(painted, new SurfaceTool(hit => At(hit).IsSome,
                (hit, _) => studio.Bring(bench => bench with { Repair = bench.Repair with { Chosen = At(hit).Map(static row => row.Stroke.Id) } })),
                static bench => bench with { Repair = bench.Repair with { Chosen = None } });

        Option<PaintedStroke> At(FaceHit hit) => painted.Rev().Find(row => row.Placed.Path == hit.Piece.Path && row.Row.Stroke.Nearest(hit.At).Past <= 0d).Map(static row => row.Row);
    }

    // --- [CONTROLS]

    private static Option<string> Unshown(StudioState state)
        => Painted(state) switch { var painted => (painted.IsEmpty, DesignMaterial.Forming.IsSucc, painted.Exists(static row => !row.Placed.Within.IsEmpty)) } switch {
            (true, _, _) or (false, true, false) => None,
            (false, false, _) => "Changed strokes show as outlines. The wall shows them once this model is opened where materials can form.",
            (false, true, true) => "Walls inside a block show their repairs as outlines.",
        };

    private static readonly Field<StudioState, double> s_year = Row.Of<StudioState, double>("Year", static state => Some(Year(state)),
        static (state, year) => With(state, held => held with { Year = Some(year) }), static _ => new Domain<double>.Measured(Scale.Free.Above(0d))) with {
        Help = "When the repair was made. The wall is as old as Age says, and a repair starts at that age until you set another year.",
    };

    private static readonly Field<StudioState, Guid> s_material = Row.Of<StudioState, Guid>("Material", static state => Coat(state).Map(static entry => entry.Id),
        static (state, id) => With(state, held => held with { Material = Some(id) }),
        static state => new Domain<Guid>.Offered(state.Materials.Filter(entry => entry.Finish.IsSome && state.Stored.ForAll(held => held.Id != entry.Id)).Map(static entry => entry.Id).Strict())) with {
        Face = static (state, id) => new Item<Guid>(state.Materials.Find(entry => entry.Id == id).Map(static entry => entry.Name).IfNone("No longer in this model")),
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
            Row.Of(static (StudioState state) => state.Bench.Repair.Erases) with { Name = "Eraser", Help = "The other end of a pen does the same.", Shown = static state => !Painted(state).IsEmpty },
            Row.Run<StudioState>("Paint", static state => Coated(state).Map(_ => Paint(state))) with { Emphasis = Emphasis.Primary, Help = "Each stroke is one undo. Press Enter when done." },
            Row.Run<StudioState>("Along an Edge", static state => Coated(state).Map(_ => Along(state))) with { Help = "Follows sills, corners or curves at the width of the brush." },
            StudioTools.Note("Forming", Unshown)) { Name = "Repair" },
        new Group<StudioState>(
            Row.Show<StudioState>("Laid", static state => Chosen(state).Bind(static chosen => chosen.Event).Map<View>(static held => new View.Text(held.Name) { Role = TypeRole.Body }).IfNone(View.Empty)) with {
                Shown = static state => Chosen(state).Exists(static chosen => chosen.Event.IsSome),
            },
            Row.Of<StudioState, double>("Stroke width", static state => Chosen(state).Map(chosen => Quantities.From(chosen.Width, state.Units.Length).Meters.ToDouble()), Widened,
                static _ => new Domain<double>.Measured(Scale.Length.Above(0.001d))),
            Row.Of<StudioState, double>("Made in year", static state => Chosen(state).Bind(static chosen => chosen.Event).Bind(static held => held.Dated).Map(static dated => dated.Date), Redated,
                static _ => new Domain<double>.Measured(Scale.Free.Above(0d))),
            Row.Run<StudioState>("Move", static state => Move(state)),
            Row.Change<StudioState>("Join to the Nearest", Joined) with { Shown = static state => Chosen(state).Exists(static chosen => !chosen.IsAlone) },
            Row.Change<StudioState>("Delete Stroke", Deleted)) {
            Name = "This stroke", Shown = static state => Chosen(state).IsSome,
        },
    ];
}
