using System.Collections.Generic;
using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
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
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using SuperLinq;

namespace Rasm.Grasshopper.Canvases;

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

    public LayoutAxis Across
        => Key switch {
            Orientation.Horizontal => Vertical,
            Orientation.Vertical => Horizontal,
        };

    // --- [GEOMETRY]

    [UseDelegateFromConstructor]
    public partial float Coordinate(PointF point);

    [UseDelegateFromConstructor]
    private partial (float Low, float Size) Extent(RectangleF box);

    public float Edge(RectangleF box, float fraction) {
        (float low, float size) = Extent(box);
        return low + size * fraction;
    }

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

public closed record ObjectPlacement {

    // --- [CASES]

    public sealed record Align(Orientation Axis, float Edge) : ObjectPlacement;

    public sealed record Space(Orientation Axis, Option<int> Gap) : ObjectPlacement;

    public sealed record Level : ObjectPlacement;

    public sealed record Tidy : ObjectPlacement;

    public sealed record Layered : ObjectPlacement;

    public sealed record Frame(RectangleF Bounds) : ObjectPlacement;

    public sealed record Grid(SnapSpace Snaps) : ObjectPlacement;

    // --- [TEXT]

    public string Verb
        => this switch {
            Align => "Align",
            Space { Gap.IsSome: true } => "Stack",
            Space => "Distribute",
            Level => "Level",
            Tidy => "Tidy",
            Layered => "Layer",
            Frame => "Frame",
            Grid => "Snap",
        };

    public Nomen Nomen
        => this switch {
            Align { Axis: var axis, Edge: var edge } => Aligned(LayoutAxis.Get(axis).Sides[int.Clamp(int.CreateSaturating(MathF.Round(edge * 2f, MidpointRounding.ToEven)), 0, 2)]),
            Space { Axis: var axis } => new Nomen($"{Verb} {axis}", $"{Verb} the selected objects {LayoutAxis.Get(axis).Adverb}."),
            Level => new Nomen("Level Wires", "Move the selected objects so their wires run straight."),
            Tidy => new Nomen(Verb, "Space, align and level the selected objects by the snapping rules."),
            Layered => new Nomen(Verb, "Lay the selected objects out in data-flow layers."),
            Frame => new Nomen(Verb, "Keep the selected objects inside a frame."),
            Grid => new Nomen(Verb, "Snap the selected objects to a snap space."),
        };

    private Nomen Aligned(string side) => new($"{Verb} {CultureInfo.InvariantCulture.TextInfo.ToTitleCase(side)}", $"{Verb} the selected objects to the {side}.");

    // --- [COMMANDS]

    private static readonly Seq<(SnappingRule Rule, Align Align)> s_edges = Seq(
        (SnappingRule.AlignLeftEdges, new Align(Orientation.Horizontal, 0f)),
        (SnappingRule.AlignMiddles, new Align(Orientation.Horizontal, 0.5f)),
        (SnappingRule.AlignRightEdges, new Align(Orientation.Horizontal, 1f)),
        (SnappingRule.AlignTopEdges, new Align(Orientation.Vertical, 0f)),
        (SnappingRule.AlignBottomEdges, new Align(Orientation.Vertical, 1f)));

    public static Seq<CanvasCommand> Commands { get; } =
        (s_edges.Map(static edge => fun((SnappingSettings _) => (ObjectPlacement)edge.Align))
            + toSeq(LayoutAxis.Items).Bind(static axis => Seq(
                fun((SnappingSettings _) => (ObjectPlacement)new Space(axis.Key, None)),
                fun((SnappingSettings settings) => (ObjectPlacement)new Space(axis.Key, Some(axis.Gap(settings))))))
            + Seq(fun(static (SnappingSettings _) => (ObjectPlacement)new Level()), fun(static (SnappingSettings _) => (ObjectPlacement)new Tidy()), fun(static (SnappingSettings _) => (ObjectPlacement)new Layered())))
        .Map(static place => new CanvasCommand(
            place(SnappingSettings.Default).Nomen,
            new CanvasAction.Edit(_ => IO.lift(static () => SnappingSettings.Current).Map(settings => Seq<DocumentEdit>(new DocumentEdit.Arrange(new ObjectQuery.Selected(), place(settings)))))) {
            Places = [new CommandPlace.Menu()],
            Enabled = static canvas => canvas.Document is { Objects.SelectedCount: > 0 },
        })
        .Strict();

    // --- [ARRANGEMENT]

    public static Seq<(IDocumentObject Object, PointF Pivot)> Arranged(Document document, Seq<IDocumentObject> objects, Seq<ObjectPlacement> placements, SnappingSettings settings) {
        Seq<IDocumentObject> rows = Movable(document, objects).Filter(static row => row.Attributes.Snappable).Strict();
        HashMap<Guid, int> places = toHashMap(rows.Map(static (row, at) => (row.InstanceId, at)));
        Seq<(PointF Pivot, RectangleF Bounds)> boxes = rows.Map(static row => (row.Attributes.Pivot, row.Attributes.AggregateBounds)).Strict();
        Arrangement arrangement = new(boxes, settings,
            memo(() => WireGraph.Of(document.Objects.Connectivity).Layers().Map(layer => layer.Choose(places.Find).Strict()).Filter(static layer => !layer.IsEmpty).Strict()),
            memo(() => toSeq(document.Objects.AllWires).Choose(wire =>
                from source in End(document, places, wire.Source).Filter(static end => end.Ends.HasOutlet)
                from target in End(document, places, wire.Target).Filter(static end => end.Ends.HasInlet)
                where source.At != target.At
                select (Source: source.At, Target: target.At, Offset: source.Ends.Outlet.Y - boxes[source.At].Pivot.Y - (target.Ends.Inlet.Y - boxes[target.At].Pivot.Y))).Strict()),
            Arrangement.Adjacency(boxes));
        Seq<float> x = arrangement.Solved(LayoutAxis.Horizontal, placements);
        Seq<float> y = arrangement.Solved(LayoutAxis.Vertical, placements);
        return rows.Map((row, at) => (Object: row, Pivot: new PointF(x[at], y[at]))).Filter(static move => move.Pivot != move.Object.Attributes.Pivot).Strict();
    }

    private static Option<(int At, IParameterAttributes Ends)> End(Document document, HashMap<Guid, int> places, Guid id)
        => from parameter in Optional(document.Objects.FindParameter(id))
           from ends in Optional(parameter.Attributes as IParameterAttributes)
           from at in places.Find(Connectivity.GetConnectiveId(parameter))
           select (at, ends);

    private static Seq<IDocumentObject> Movable(Document document, Seq<IDocumentObject> items) {
        LanguageExt.HashSet<Guid> movable = toHashSet((items + Reachability.From(items, members => members.Bind(member => Held(document, member))))
            .Filter(member => Held(document, member).IsEmpty)
            .Map(static member => member.InstanceId));
        return toSeq(document.Objects.Forwards).Filter(item => movable.Contains(item.InstanceId)).Strict();
    }

    private static Seq<IDocumentObject> Held(Document document, IDocumentObject member)
        => member switch {
            IPin pin => Optional(Pins.FindObject(pin, document)).Filter(target => Pins.BothAgree(pin, target)).ToSeq(),
            GroupObject group => toSeq(group.Content),
            _ => [],
        };

    // --- [NUDGES]

    private sealed record Nudge(Document Document, HashMap<Guid, PivotAction> Started);

    internal static IO<Unit> Nudged(Canvas canvas, IO<bool> enabled)
        => from gesture in IO.lift(static () => Ref(Option<Nudge>.None))
           from released in Products.Released(Ended(gesture))
           from pressed in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
               .Within(args => Offset(args).Traverse(offset =>
                   from stale in when(IO.lift(() => gesture.Value.Exists(held => !ReferenceEquals(held.Document, canvas.Document))), Ended(gesture)).As()
                   from allowed in enabled
                   from moved in when(allowed && canvas.AllowedActions.AllowDrag, Moved(canvas, gesture, args, offset)).As()
                   select unit).As().Map(static _ => unit))
           from lifted in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyUp += handler, handler => canvas.KeyUp -= handler)
               .Within(args => when(Direction(args.Key).IsSome, Ended(gesture)).As())
           from lost in HostEvent.Of<EventArgs>(handler => canvas.LostFocus += handler, handler => canvas.LostFocus -= handler).Within(_ => Ended(gesture))
           select unit;

    private static Option<SizeF> Offset(KeyEventArgs args)
        => Direction(args.Key).Filter(_ => !args.Handled).Bind(direction => args.Modifiers switch {
            Keys.None => Some(direction),
            Keys.Shift => Some(direction * new SizeF(LayoutAxis.Horizontal.Gap(SnappingSettings.Current), LayoutAxis.Vertical.Gap(SnappingSettings.Current))),
            _ => None,
        });

    private static Option<SizeF> Direction(Keys key)
        => key switch {
            Keys.Left => Some(new SizeF(-1f, 0f)),
            Keys.Right => Some(new SizeF(1f, 0f)),
            Keys.Up => Some(new SizeF(0f, -1f)),
            Keys.Down => Some(new SizeF(0f, 1f)),
            _ => None,
        };

    private static IO<Unit> Moved(Canvas canvas, Ref<Option<Nudge>> gesture, KeyEventArgs args, SizeF offset)
        => Optional(canvas.Document)
            .Map(static document => (Document: document, Rows: Movable(document, toSeq(document.Objects.SelectedObjects))))
            .Filter(static move => !move.Rows.IsEmpty)
            .Traverse(move =>
                from started in IO.lift(() => atomic(() => gesture.Swap(held => {
                    HashMap<Guid, PivotAction> prior = held.Map(static nudge => nudge.Started).IfNone(HashMap<Guid, PivotAction>());
                    return Some(new Nudge(move.Document, prior.TryAddRange(move.Rows.Filter(row => !prior.ContainsKey(row.InstanceId)).Map(static row => (row.InstanceId, new PivotAction(row))))));
                })))
                from shifted in IO.lift(() => move.Rows.Iter(row => row.Attributes.Pivot += offset))
                from handled in IO.lift(() => args.Handled = true)
                from redrawn in IO.lift(() => canvas.Invalidate())
                select unit)
            .As()
            .Map(static _ => unit);

    private static IO<Unit> Ended(Ref<Option<Nudge>> gesture)
        => gesture.Exchange(static _ => None).Bind(static held => held.Traverse(static nudge => DocumentEdit.Apply(
                nudge.Document,
                Named("Nudge", nudge.Started.Count),
                new DocumentEdit.Effect(actions => IO.lift(() => nudge.Started.Values.Iter(action => actions.Add(action)))))).As())
            .Map(static _ => unit);

    private static VerbNoun Named(string verb, int count)
        => new(verb, count switch {
            1 => "Object",
            _ => "Objects",
        });

    // --- [SOLUTION]

    private sealed record Tie(Constraint Constraint, params Seq<int> Linked);

    private sealed record Arrangement(
        Seq<(PointF Pivot, RectangleF Bounds)> Boxes,
        SnappingSettings Settings,
        Memo<Seq<Seq<int>>> Layers,
        Memo<Seq<(int Source, int Target, float Offset)>> Levels,
        Func<LayoutAxis, Seq<(int A, int B)>> Pairs) {

        private Seq<int> Places => toSeq(Enumerable.Range(0, Boxes.Count));

        public Seq<float> Solved(LayoutAxis axis, Seq<ObjectPlacement> placements) {
            Seq<Variable> pivots = Boxes.Map(static _ => new Variable()).Strict();
            Axial held = new(this, axis, pivots);
            Seq<Tie> ties = placements.Bind(held.Ties).Strict();
            AdjacencyGraph<int, SEquatableEdge<int>> linked = ties.Bind(static tie => Paired(tie.Linked)).Map(static pair => new SEquatableEdge<int>(pair.A, pair.B)).ToAdjacencyGraph();
            linked.AddVertexRange(Places);
            Dictionary<int, int> components = [];
            _ = linked.WeaklyConnectedComponents(components);
            ILookup<int, Constraint> constraints = ties.ToLookup(tie => components[tie.Linked[0]], static tie => tie.Constraint);
            toSeq(components.GroupBy(static row => row.Value, static row => row.Key)).Iter(component => {
                int anchor = component.MinBy(at => (held.Coordinate(at), at));
                double weak = Strength.Weak / component.Count();
                Solver solver = new();
                toSeq(constraints[component.Key].Concat(component.Select(at => held.Kept(at, (at - anchor) switch {
                    0 => Strength.Medium,
                    _ => weak,
                })))).Iter(solver.AddConstraint);
                solver.Solve();
            });
            return pivots.Map(static pivot => (float)pivot.Value).Strict();
        }

        internal static Seq<(T A, T B)> Paired<T>(Seq<T> ordered) => ordered.Zip(ordered.Tail, static (a, b) => (a, b)).Strict();

        internal static Func<LayoutAxis, Seq<(int A, int B)>> Adjacency(Seq<(PointF Pivot, RectangleF Bounds)> boxes)
            => memoUnsafe((LayoutAxis axis) => {
                int[] ordered = [.. Enumerable.Range(0, boxes.Count).OrderBy(at => axis.Rank(boxes[at].Bounds))];
                return toSeq(ordered.Index()).Choose(row => ordered.Skip(row.Index + 1)
                    .Where(other => axis.Adjacent(boxes[row.Item].Bounds, boxes[other].Bounds)).Select(other => Some((A: row.Item, B: other))).FirstOrDefault()).Strict();
            });

        private sealed record Axial(Arrangement Of, LayoutAxis Axis, Seq<Variable> Pivots) {
            public Seq<Tie> Ties(ObjectPlacement placement)
                => placement switch {
                    Align { Axis: var axis, Edge: var edge } when axis == Axis.Key => Aligned(edge),
                    Space { Axis: var axis, Gap: var gap } when axis == Axis.Key => Spaced(toSeq(Of.Places.OrderBy(at => Edge(at, 0f))), gap),
                    Align or Space => [],
                    Level => Levelled(),
                    Tidy => Tidied(),
                    Layered when Axis.Key is Orientation.Horizontal => Paired(Of.Layers.Value)
                        .Map(static adjacent => (adjacent.A, adjacent.B, Boundary: new Variable()))
                        .Strict()
                        .Bind(row => row.A.Map(a => new Tie(Constraint.LessEqual(Side(a, 1f), row.Boundary, Strength.Strong), a, row.B[0]))
                            + row.B.Map(b => new Tie(Constraint.GreaterEqual(Side(b, 0f) - row.Boundary, Axis.Gap(Of.Settings), Strength.Strong), row.A[0], b)))
                        + Of.Layers.Value.Bind(Paired).Map(pair => new Tie(Constraint.Equal(Side(pair.A, 0f), Side(pair.B, 0f), Strength.Strong), pair.A, pair.B)),
                    Layered => Of.Layers.Value.Bind(layer => Spaced(layer, Some(Axis.Gap(Of.Settings)))),
                    Frame { Bounds: var bounds } => Of.Places.Bind(at => Seq(
                        new Tie(Constraint.GreaterEqual(Side(at, 0f), Axis.Edge(bounds, 0f), Strength.Strong), at),
                        new Tie(Constraint.LessEqual(Side(at, 1f), Axis.Edge(bounds, 1f), Strength.Strong), at))),
                    Grid { Snaps: var snaps } => Of.Places.Map(at => new Tie(Constraint.Equal(Pivots[at], Axis.Coordinate(Snapped(snaps, Of.Boxes[at].Pivot)), Strength.Strong), at)),
                };

            private static PointF Snapped(SnapSpace snaps, PointF pivot) {
                snaps.Snap(pivot.X, pivot.Y, out double x, out double y, out _);
                return new PointF((float)x, (float)y);
            }

            private Seq<Tie> Aligned(float edge) {
                Seq<float> edges = Of.Places.Map(at => Edge(at, edge)).Strict();
                float coordinate = float.Lerp(edges.Min(float.MaxValue), edges.Max(float.MinValue), edge);
                return Of.Places.Map(at => new Tie(Constraint.Equal(Side(at, edge), coordinate, Strength.Strong), at));
            }

            private Seq<Tie> Spaced(Seq<int> ordered, Option<int> gap)
                => gap.Match(
                    Some: size => Paired(ordered).Map(pair => new Tie(Constraint.Equal(Between(pair.A, pair.B), size, Strength.Strong), pair.A, pair.B)),
                    None: () => toSeq(ordered.Window(3, static triple => (A: triple[0], B: triple[1], C: triple[2])))
                        .Map(triple => new Tie(Constraint.Equal(Between(triple.A, triple.B), Between(triple.B, triple.C), Strength.Strong), triple.A, triple.B, triple.C))
                        + (ordered.Count switch {
                            > 2 => Seq(ordered.Head, ordered.Last).Somes(),
                            _ => [],
                        }).Map(end => new Tie(Kept(end, Strength.Strong), end)));

            private Seq<Tie> Levelled()
                => Axis.Key switch {
                    Orientation.Vertical => Of.Levels.Value.Map(wire => new Tie(Constraint.Equal(Pivots[wire.Target] - Pivots[wire.Source], wire.Offset, Strength.Medium), wire.Source, wire.Target)),
                    Orientation.Horizontal => [],
                };

            private Seq<Tie> Tidied()
                => Of.Pairs(Axis).Map(pair => new Tie(Constraint.LessEqual(Side(pair.A, 1f), Side(pair.B, 0f), Strength.Required), pair.A, pair.B))
                    + (Axis.SpacesGaps(Of.Settings) ? Of.Pairs(Axis).Map(pair => new Tie(Constraint.Equal(Between(pair.A, pair.B), Axis.Gap(Of.Settings), Strength.Strong), pair.A, pair.B)) : [])
                    + (from pair in Of.Pairs(Axis.Across)
                       from edge in toSeq(s_edges.Filter(edge => edge.Align.Axis == Axis.Key && Of.Settings.Rules.HasFlag(edge.Rule))
                           .Map(edge => (Fraction: edge.Align.Edge, Delta: Math.Abs(Edge(pair.A, edge.Align.Edge) - Edge(pair.B, edge.Align.Edge))))
                           .Filter(near => near.Delta <= Of.Settings.EdgeRadius).OrderBy(static near => near.Delta).Take(1))
                       select new Tie(Constraint.Equal(Side(pair.A, edge.Fraction), Side(pair.B, edge.Fraction), Strength.Strong), pair.A, pair.B))
                    + (Of.Settings.AlignWires ? Levelled() : []);

            public float Coordinate(int at) => Axis.Coordinate(Of.Boxes[at].Pivot);

            private float Edge(int at, float fraction) => Axis.Edge(Of.Boxes[at].Bounds, fraction);

            private Expression Side(int at, float fraction) => Pivots[at] + (Edge(at, fraction) - Coordinate(at));

            private Expression Between(int a, int b) => Side(b, 0f) - Side(a, 1f);

            public Constraint Kept(int at, double strength) => Constraint.Equal(Pivots[at], Coordinate(at), strength);
        }
    }
}
