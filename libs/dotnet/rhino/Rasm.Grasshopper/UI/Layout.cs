using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Snap;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Nanoray.Kiwi;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.Grasshopper.Doc;
using Rasm.Rhino;
using SuperLinq;

namespace Rasm.Grasshopper.UI;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<Orientation>(SkipIComparable = true, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class LayoutAxis {

    // --- [ITEMS]

    public static readonly LayoutAxis Horizontal = new(
        Orientation.Horizontal, Seq("left", "centre", "right"), "horizontally",
        static point => point.X, static box => (box.Left, box.Width), static box => box.Left,
        static (a, b) => a.Top <= b.Bottom && b.Top <= a.Bottom && (a.Right < b.Left || b.Right < a.Left),
        static settings => settings.HorizontalGapSize, static settings => settings.SpaceHorizontalGaps);
    public static readonly LayoutAxis Vertical = new(
        Orientation.Vertical, Seq("top", "middle", "bottom"), "vertically",
        static point => point.Y, static box => (box.Top, box.Height), static box => box.MiddleY,
        static (a, b) => a.Left <= b.Right && b.Left <= a.Right,
        static settings => settings.VerticalGapSize, static settings => settings.SpaceVerticalGaps);

    // --- [TEXT]

    public Seq<string> Sides { get; }

    public string Adverb { get; }

    // --- [GEOMETRY]

    [UseDelegateFromConstructor]
    public partial float Coordinate(PointF point);

    [UseDelegateFromConstructor]
    private partial (float Low, float Size) Extent(RectangleF box);

    public float Edge(RectangleF box, float fraction) => Extent(box) switch { var (low, size) => low + (size * fraction) };

    [UseDelegateFromConstructor]
    public partial float Rank(RectangleF box);

    [UseDelegateFromConstructor]
    public partial bool Adjacent(RectangleF a, RectangleF b);

    // --- [GAPS]

    [UseDelegateFromConstructor]
    public partial int Gap(SnappingSettings settings);

    [UseDelegateFromConstructor]
    public partial bool SpacesGaps(SnappingSettings settings);
}

[Union]
public abstract partial record ObjectPlacement {
    public string Verb => Switch(
        align: static _ => "Align", space: static p => p.Gap.IsSome ? "Stack" : "Distribute", level: static _ => "Level",
        tidy: static _ => "Tidy", layered: static _ => "Layer", frame: static _ => "Frame", grid: static _ => "Snap");

    public Nomen Face => Switch(Verb,
        align: static (verb, p) => LayoutAxis.Get(p.Axis).Sides[int.Clamp((int)MathF.Round(p.Edge * 2f, MidpointRounding.ToEven), 0, 2)] switch {
            var side => new Nomen($"{verb} {CultureInfo.InvariantCulture.TextInfo.ToTitleCase(side)}", $"{verb} the selected objects to the {side}."),
        },
        space: static (verb, p) => new Nomen($"{verb} {p.Axis}", $"{verb} the selected objects {LayoutAxis.Get(p.Axis).Adverb}."),
        level: static (_, _) => new Nomen("Level Wires", "Move the selected objects so their wires run straight."),
        tidy: static (verb, _) => new Nomen(verb, "Space, align and level the selected objects by the snapping rules."),
        layered: static (verb, _) => new Nomen(verb, "Lay the selected objects out in data-flow layers."),
        frame: static (verb, _) => new Nomen(verb, "Keep the selected objects inside a frame."),
        grid: static (verb, _) => new Nomen(verb, "Snap the selected objects to a snap space."));

    public sealed record Align(Orientation Axis, float Edge) : ObjectPlacement;
    public sealed record Space(Orientation Axis, Option<int> Gap) : ObjectPlacement;
    public sealed record Level : ObjectPlacement;
    public sealed record Tidy : ObjectPlacement;
    public sealed record Layered : ObjectPlacement;
    public sealed record Frame(RectangleF Bounds) : ObjectPlacement;
    public sealed record Grid(SnapSpace Snaps) : ObjectPlacement;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Placements {

    // --- [COMMANDS]

    private static readonly Seq<(SnappingRule Rule, ObjectPlacement.Align Align)> Edges = Seq(
        (SnappingRule.AlignLeftEdges, new ObjectPlacement.Align(Orientation.Horizontal, 0f)),
        (SnappingRule.AlignMiddles, new ObjectPlacement.Align(Orientation.Horizontal, 0.5f)),
        (SnappingRule.AlignRightEdges, new ObjectPlacement.Align(Orientation.Horizontal, 1f)),
        (SnappingRule.AlignTopEdges, new ObjectPlacement.Align(Orientation.Vertical, 0f)),
        (SnappingRule.AlignBottomEdges, new ObjectPlacement.Align(Orientation.Vertical, 1f)));

    public static Seq<Command> Commands =>
        (Edges.Map(static edge => (Func<SnappingSettings, ObjectPlacement>)(_ => edge.Align))
         + toSeq(LayoutAxis.Items).Bind(static axis => Seq<Func<SnappingSettings, ObjectPlacement>>(
             _ => new ObjectPlacement.Space(axis.Key, None),
             settings => new ObjectPlacement.Space(axis.Key, Some(axis.Gap(settings)))))
         + Seq<Func<SnappingSettings, ObjectPlacement>>(static _ => new ObjectPlacement.Level(), static _ => new ObjectPlacement.Tidy(), static _ => new ObjectPlacement.Layered()))
        .Map(static place => Chrome.Run(
            place(SnappingSettings.Default).Face,
            canvas => IO.lift(static () => SnappingSettings.Current).Bind(settings => Selected(place(settings))(canvas)),
            enabled: static canvas => canvas.Document is { Objects.SelectedCount: > 0 }));

    public static Func<Canvas, IO<Unit>> Selected(ObjectPlacement placement) =>
        canvas =>
            from document in IO.lift(() => Conversions.Required(canvas.Document, subject: placement.Verb))
            from arranged in Arrange(document, toSeq(document.Objects.SelectedObjects).Map(static item => item.InstanceId), Seq(placement))
            select unit;

    // --- [NUDGES]

    private sealed record Nudge(Document Document, HashMap<Guid, PivotAction> Started);

    public static IO<Unit> Nudging(Canvas canvas, IO<bool> enabled) =>
        from gesture in use(IO.lift(static () => Ref(Option<Nudge>.None)), Ended)
        from pressed in Subscriptions.Inline<KeyEventArgs>(h => canvas.KeyDown += h, h => canvas.KeyDown -= h).Attach(args => Offset(args).Filter(_ => !args.Handled).Match(
            Some: offset =>
                from moved in when(gesture.Value.Exists(held => !ReferenceEquals(held.Document, canvas.Document)), Ended(gesture)).As()
                from allowed in enabled
                from nudged in IO.lift(() => Optional(canvas.Document).Filter(_ => allowed && canvas.AllowedActions.AllowDrag).Iter(document => Nudged(canvas, document, offset, gesture, args)))
                select unit,
            None: static () => unitIO))
        from released in Subscriptions.Inline<KeyEventArgs>(h => canvas.KeyUp += h, h => canvas.KeyUp -= h).Attach(args => when(Direction(args.Key).IsSome, Ended(gesture)).As())
        from blurred in Subscriptions.Inline<EventArgs>(h => canvas.LostFocus += h, h => canvas.LostFocus -= h).Attach(_ => Ended(gesture))
        select unit;

    private static Option<SizeF> Direction(Keys key) =>
        key switch {
            Keys.Left => Some(new SizeF(-1f, 0f)),
            Keys.Right => Some(new SizeF(1f, 0f)),
            Keys.Up => Some(new SizeF(0f, -1f)),
            Keys.Down => Some(new SizeF(0f, 1f)),
            _ => None,
        };

    private static Option<SizeF> Offset(KeyEventArgs args) =>
        from direction in Direction(args.Key)
        from step in args.Modifiers switch {
            Keys.None => Some(new SizeF(1f, 1f)),
            Keys.Shift => Some(new SizeF(LayoutAxis.Horizontal.Gap(SnappingSettings.Current), LayoutAxis.Vertical.Gap(SnappingSettings.Current))),
            _ => Option<SizeF>.None,
        }
        select direction * step;

    private static Unit Nudged(Canvas canvas, Document document, SizeF offset, Ref<Option<Nudge>> gesture, KeyEventArgs args) {
        Seq<IDocumentObject> rows = Rows(document, toHashSet(toSeq(document.Objects.SelectedObjects).Bind(item => Movable(document, item))));
        if (rows.IsEmpty) return unit;
        atomic(() => gesture.Swap(held => Some(new Nudge(document, rows.Fold(
            held.Map(static nudge => nudge.Started).IfNone(HashMap<Guid, PivotAction>()),
            static (started, row) => started.ContainsKey(row.InstanceId) ? started : started.Add(row.InstanceId, new PivotAction(row)))))));
        rows.Iter(row => row.Attributes.Pivot += offset);
        args.Handled = true;
        canvas.Invalidate();
        return unit;
    }

    private static IO<Unit> Ended(Ref<Option<Nudge>> gesture) =>
        from held in gesture.Exchange(static _ => None)
        from committed in held.Traverse(static nudge => DocumentEdits.Commit(nudge.Document, Named("Nudge", nudge.Started.Count), actions =>
            IO.lift(() => nudge.Started.Values.Iter(action => actions.Add(action))))).As()
        select unit;

    // --- [ARRANGEMENT]

    private sealed record WireLevel(Guid Source, Guid Target, float Offset);

    private sealed record Move(IDocumentObject Object, PointF Pivot);

    public static IO<bool> Arrange(Document document, Seq<Guid> objects, Seq<ObjectPlacement> placements) =>
        IO.lift(() => Solved(
                document,
                Rows(document, toHashSet(objects.Choose(id => Optional(document.Objects.Find(id))).Bind(item => Movable(document, item)))).Filter(static row => row.Attributes.Snappable).Strict(),
                placements))
            .Bind(moves => Placed(document, placements is [var single] ? single.Verb : "Arrange", moves));

    private static Seq<Guid> Movable(Document document, IDocumentObject item) {
        System.Collections.Generic.HashSet<Guid> seen = [item.InstanceId];
        return toSeq(SuperEnumerable.TraverseDepthFirst(
                (Member: item, Children: Children(item)),
                held => held.Children.Filter(child => seen.Add(child.InstanceId)).Map(child => (Member: child, Children: Children(child)))))
            .Filter(static held => held.Children.IsEmpty)
            .Map(static held => held.Member.InstanceId).Strict();

        Seq<IDocumentObject> Children(IDocumentObject member) => member switch {
            IPin pin => Optional(Pins.FindObject(pin, document)).Filter(target => Pins.BothAgree(pin, target)).ToSeq(),
            GroupObject group => toSeq(group.Content),
            _ => [],
        };
    }

    private static Seq<IDocumentObject> Rows(Document document, HashSet<Guid> objects) =>
        toSeq(document.Objects.Forwards).Filter(item => objects.Contains(item.InstanceId)).Strict();

    private static Seq<Move> Solved(Document document, Seq<IDocumentObject> rows, Seq<ObjectPlacement> placements) {
        HashMap<Guid, IDocumentObject> lookup = toHashMap(rows.Map(static row => (row.InstanceId, row)));
        Memo<Seq<Seq<IDocumentObject>>> layers = memo(() =>
            WireGraph.Of(document.Objects.Connectivity).Layers().Map(layer => layer.Choose(id => lookup.Find(id))).Filter(static layer => !layer.IsEmpty).Strict());
        Memo<Seq<WireLevel>> levels = memo(() => toSeq(document.Objects.AllWires).Choose(wire =>
            from outlet in Optional(document.Objects.FindParameter(wire.Source)?.Attributes as IParameterAttributes).Filter(static ends => ends.HasOutlet)
            from inlet in Optional(document.Objects.FindParameter(wire.Target)?.Attributes as IParameterAttributes).Filter(static ends => ends.HasInlet)
            from source in lookup.Find(Connectivity.GetConnectiveId(document, wire.Source))
            from target in lookup.Find(Connectivity.GetConnectiveId(document, wire.Target))
            where source.InstanceId != target.InstanceId
            select new WireLevel(source.InstanceId, target.InstanceId, outlet.Outlet.Y - source.Attributes.Pivot.Y - (inlet.Inlet.Y - target.Attributes.Pivot.Y))).Strict());
        HashMap<Guid, float> x = Along(LayoutAxis.Horizontal, memo(static () => Seq<WireLevel>()));
        HashMap<Guid, float> y = Along(LayoutAxis.Vertical, levels);
        return rows.Map(row => new Move(row, new PointF(x[row.InstanceId], y[row.InstanceId]))).Strict();

        HashMap<Guid, float> Along(LayoutAxis axis, Memo<Seq<WireLevel>> wired) =>
            new Arrangement(axis, rows, toHashMap(rows.Map(static row => (row.InstanceId, new Variable()))), SnappingSettings.Current, layers, wired).Solved(placements);
    }

    private sealed record Arrangement(
        LayoutAxis Axis, Seq<IDocumentObject> Rows, HashMap<Guid, Variable> Pivots, SnappingSettings Settings, Memo<Seq<Seq<IDocumentObject>>> Layers, Memo<Seq<WireLevel>> Levels) {

        // --- [SOLUTION]

        private sealed record Rule(Constraint Constraint, Seq<Guid> Linked);

        public HashMap<Guid, float> Solved(Seq<ObjectPlacement> placements) {
            Seq<Rule> rules = placements.Bind(placement => placement.Switch(this,
                align: static (held, p) => p.Axis == held.Axis.Key ? held.Aligned(p.Edge) : [],
                space: static (held, p) => p.Axis == held.Axis.Key ? held.Spaced(toSeq(held.Rows.OrderBy(row => held.Edge(row, 0f))), p.Gap) : [],
                level: static (held, _) => held.Levelled(),
                tidy: static (held, _) => held.Tidied() + (held.Settings.AlignWires ? held.Levelled() : []),
                layered: static (held, _) => held.Layered(),
                frame: static (held, p) => held.Framed(p.Bounds),
                grid: static (held, p) => held.Snapped(p.Snaps))).Strict();
            AdjacencyGraph<Guid, SEquatableEdge<Guid>> linked = rules.Bind(static rule => toSeq(rule.Linked.Window(2, static pair => new SEquatableEdge<Guid>(pair[0], pair[1])))).ToAdjacencyGraph<Guid, SEquatableEdge<Guid>>(allowParallelEdges: false);
            linked.AddVertexRange(Rows.Map(static row => row.InstanceId));
            IOrderedEnumerable<IDocumentObject> ordered = Rows.OrderBy(row => Axis.Coordinate(row.Attributes.Pivot));
            HashMap<Guid, double> strengths = toHashMap(
                from component in toSeq(linked.CondensateWeaklyConnected<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>().Vertices)
                let anchor = ordered.First(row => component.ContainsVertex(row.InstanceId)).InstanceId
                from vertex in toSeq(component.Vertices)
                select (vertex, vertex == anchor ? Strength.Medium : Strength.Weak / component.VertexCount));
            Solver solver = new();
            rules.Map(static rule => rule.Constraint).Concat(Rows.Map(row => Kept(row, strengths[row.InstanceId]))).Iter(solver.AddConstraint);
            solver.Solve();
            return Pivots.Map(static pivot => (float)pivot.Value);
        }

        // --- [CONSTRAINTS]

        private Seq<Rule> Aligned(float edge) =>
            Rows.Map(row => Edge(row, edge)).Fold((Low: float.MaxValue, High: float.MinValue), static (range, value) => (float.Min(range.Low, value), float.Max(range.High, value))) switch {
                var range => Rows.Map(row => new Rule(Constraint.Equal(Side(row, edge), range.Low + ((range.High - range.Low) * edge), Strength.Strong), [])),
            };

        private Seq<Rule> Spaced(Seq<IDocumentObject> ordered, Option<int> gap) =>
            gap.Match(
                Some: size => toSeq(ordered.Window(2, static pair => (A: pair[0], B: pair[1]))).Map(pair => Linked(Constraint.Equal(Between(pair.A, pair.B), size, Strength.Strong), pair.A, pair.B)),
                None: () => toSeq(ordered.Window(3, static triple => (A: triple[0], B: triple[1], C: triple[2])))
                    .Map(triple => Linked(Constraint.Equal(Between(triple.A, triple.B), Between(triple.B, triple.C), Strength.Strong), triple.A, triple.B, triple.C))
                    + (ordered.Count > 2 ? Seq(ordered.Head, ordered.Last).Somes() : []).Map(end => new Rule(Kept(end, Strength.Strong), [])));

        private Seq<Rule> Levelled() =>
            Levels.Value.Map(wire => new Rule(Constraint.Equal(Pivots[wire.Target] - Pivots[wire.Source], wire.Offset, Strength.Medium), Seq(wire.Source, wire.Target)));

        private Seq<Rule> Tidied() =>
            Pairs(Axis) switch {
                var along => along.Map(pair => Linked(Constraint.LessEqual(Side(pair.A, 1f), Side(pair.B, 0f), Strength.Required), pair.A, pair.B))
                    + along.Filter(_ => Axis.SpacesGaps(Settings)).Map(pair => Linked(Constraint.Equal(Between(pair.A, pair.B), Axis.Gap(Settings), Strength.Strong), pair.A, pair.B))
                    + Pairs(Axis == LayoutAxis.Horizontal ? LayoutAxis.Vertical : LayoutAxis.Horizontal).Choose(pair => Nearest(pair.A, pair.B)
                        .Map(edge => Linked(Constraint.Equal(Side(pair.A, edge), Side(pair.B, edge), Strength.Strong), pair.A, pair.B))),
            };

        private Option<float> Nearest(IDocumentObject a, IDocumentObject b) =>
            Edges
                .Filter(edge => edge.Align.Axis == Axis.Key && Settings.Rules.HasFlag(edge.Rule))
                .Map(edge => (Fraction: edge.Align.Edge, Delta: Math.Abs(Edge(a, edge.Align.Edge) - Edge(b, edge.Align.Edge))))
                .Filter(candidate => candidate.Delta <= Settings.EdgeRadius)
                .Strict() switch {
                    { IsEmpty: true } => None,
                    var near => Some(near.MinBy(static candidate => candidate.Delta).Fraction),
                };

        private Seq<Rule> Layered() =>
            Axis == LayoutAxis.Horizontal
                ? toSeq(Layers.Value.Window(2, static window => (Left: window[0], Right: window[1]))).Bind(adjacent => new Variable() switch {
                    var boundary => adjacent.Left.Map(a => Linked(Constraint.LessEqual(Side(a, 1f), boundary, Strength.Strong), a, adjacent.Right[0]))
                        + adjacent.Right.Map(b => Linked(Constraint.GreaterEqual(Side(b, 0f) - boundary, Axis.Gap(Settings), Strength.Strong), adjacent.Left[0], b)),
                })
                  + (from layer in Layers.Value
                     from neighbours in toSeq(layer.Window(2, static window => (A: window[0], B: window[1])))
                     select Linked(Constraint.Equal(Side(neighbours.A, 0f), Side(neighbours.B, 0f), Strength.Strong), neighbours.A, neighbours.B))
                : Layers.Value.Bind(layer => Spaced(layer, Some(Axis.Gap(Settings))));

        private Seq<Rule> Framed(RectangleF bounds) =>
            Rows.Bind(row => Seq(
                new Rule(Constraint.GreaterEqual(Side(row, 0f), Axis.Edge(bounds, 0f), Strength.Strong), []),
                new Rule(Constraint.LessEqual(Side(row, 1f), Axis.Edge(bounds, 1f), Strength.Strong), [])));

        private Seq<Rule> Snapped(SnapSpace snaps) =>
            Rows.Map(row => {
                snaps.Snap(row.Attributes.Pivot.X, row.Attributes.Pivot.Y, out double x, out double y, out _);
                return new Rule(Constraint.Equal(Pivots[row.InstanceId], Axis.Coordinate(new PointF((float)x, (float)y)), Strength.Strong), []);
            });

        private Seq<(IDocumentObject A, IDocumentObject B)> Pairs(LayoutAxis axis) {
            HashMap<Guid, int> order = toHashMap(Rows.Map(static (row, index) => (row.InstanceId, index)));
            return Rows.Choose(a => Optional(Rows.Filter(b => Precedence(b).CompareTo(Precedence(a)) > 0 && axis.Adjacent(a.Attributes.AggregateBounds, b.Attributes.AggregateBounds)).MinBy(Precedence)).Map(b => (a, b))).Strict();

            (float Rank, int Order) Precedence(IDocumentObject row) => (axis.Rank(row.Attributes.AggregateBounds), order[row.InstanceId]);
        }

        // --- [TERMS]

        private float Edge(IDocumentObject row, float fraction) => Axis.Edge(row.Attributes.AggregateBounds, fraction);

        private Expression Side(IDocumentObject row, float fraction) => Pivots[row.InstanceId] + (Edge(row, fraction) - Axis.Coordinate(row.Attributes.Pivot));

        private Expression Between(IDocumentObject a, IDocumentObject b) => Side(b, 0f) - Side(a, 1f);

        private Constraint Kept(IDocumentObject row, double strength) => Constraint.Equal(Pivots[row.InstanceId], Axis.Coordinate(row.Attributes.Pivot), strength);

        private static Rule Linked(Constraint constraint, params Seq<IDocumentObject> objects) => new(constraint, objects.Map(static row => row.InstanceId));
    }

    // --- [MOVES]

    private static IO<bool> Placed(Document document, string verb, Seq<Move> moves) =>
        moves.Filter(static move => move.Pivot != move.Object.Attributes.Pivot).Strict() switch {
            { IsEmpty: true } => IO.pure(value: false),
            var changed => DocumentEdits.Commit(document, Named(verb, changed.Count), actions => IO.lift(() => {
                changed.Iter(move => actions.Add(new PivotAction(move.Object)));
                changed.Iter(static move => move.Object.Attributes.Pivot = move.Pivot);
                return true;
            })),
        };

    private static VerbNoun Named(string verb, int count) => new(verb, count is 1 ? "Object" : "Objects");
}
