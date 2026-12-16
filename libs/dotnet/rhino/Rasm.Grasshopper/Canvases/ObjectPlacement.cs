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
using Grasshopper2.Undo.Actions;
using Nanoray.Kiwi;
using QuikGraph.Collections;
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

    private Seq<string> Sides { get; }

    public Nomen Alignment(float edge, string verb) {
        string side = Sides[int.Clamp(int.CreateSaturating(float.Round(edge * (Sides.Count - 1), MidpointRounding.ToEven)), 0, Sides.Count - 1)];
        return new($"{verb} {CultureInfo.InvariantCulture.TextInfo.ToTitleCase(side)}", $"{verb} the selected objects to the {side}.");
    }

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

    public sealed record Grid(SnapSpace Snaps) : ObjectPlacement {
        public Option<double> Cutoff { get; init; }

        public (PointF Point, Option<string> Description) Snap(PointF pivot)
            => Cutoff.Match(
                Some: cutoff => {
                    ArgumentOutOfRangeException.ThrowIfNegative(cutoff);
                    Snaps.Snap(pivot.X, pivot.Y, cutoff, out double x, out double y, out string description);
                    return double.Hypot(x - pivot.X, y - pivot.Y) <= cutoff
                        ? (new PointF((float)x, (float)y), Optional(description))
                        : (pivot, Option<string>.None);
                },
                None: () => {
                    Snaps.Snap(pivot.X, pivot.Y, out double x, out double y, out string description);
                    return (new PointF((float)x, (float)y), Optional(description));
                });
    }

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
            Align { Axis: var axis, Edge: var edge } => LayoutAxis.Get(axis).Alignment(edge, Verb),
            Space { Axis: var axis } => new Nomen($"{Verb} {axis}", $"{Verb} the selected objects {LayoutAxis.Get(axis).Adverb}."),
            Level => new Nomen("Level Wires", "Move the selected objects so their wires run straight."),
            Tidy => new Nomen(Verb, "Space, align and level the selected objects by the snapping rules."),
            Layered => new Nomen(Verb, "Lay the selected objects out in data-flow layers."),
            Frame => new Nomen(Verb, "Keep the selected objects inside a frame."),
            Grid => new Nomen(Verb, "Snap the selected objects to a snap space."),
        };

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
        Seq<(PointF Pivot, RectangleF Bounds)> boxes = rows.Map(static row => (row.Attributes.Pivot, row.Attributes.AggregateBounds)).Strict();
        Seq<PointF> pivots = placements switch {
            [] => [],
            [Grid grid] => boxes.Map(box => grid.Snap(box.Pivot).Point),
            _ => new Arrangement(document, rows, boxes, settings).Solve(placements),
        };
        return pivots.Map((pivot, at) => (Object: rows[at], Pivot: pivot, Initial: boxes[at].Pivot))
            .Filter(static move => move.Pivot != move.Initial).Map(static move => (move.Object, move.Pivot)).Strict();
    }

    private static Seq<IDocumentObject> Movable(Document document, Seq<IDocumentObject> items) {
        Func<IDocumentObject, Seq<IDocumentObject>> contents = memoUnsafe((IDocumentObject item) => item switch {
            IPin pin => Optional(Pins.FindObject(pin, document)).Filter(target => Pins.BothAgree(pin, target)).ToSeq(),
            GroupObject group => toSeq(group.Content).Strict(),
            _ => Seq<IDocumentObject>(),
        });
        LanguageExt.HashSet<Guid> leaves = toHashSet((items + Reachability.From(items, members => members.Bind(contents)))
            .Filter(item => contents(item).IsEmpty).Map(static item => item.InstanceId));
        return toSeq(document.Objects.Forwards).Filter(item => leaves.Contains(item.InstanceId)).Strict();
    }

    // --- [NUDGES]

    internal static IO<Unit> Nudged(Canvas canvas, IO<bool> enabled)
        => IO.lift(() => {
            Ref<Option<(Document Document, HashMap<Guid, PivotAction> Starts)>> gesture = Ref(Option<(Document Document, HashMap<Guid, PivotAction> Starts)>.None);
            void Move(Document document, Seq<IDocumentObject> rows, KeyEventArgs args, SizeF offset) {
                HashMap<Guid, PivotAction> prior = gesture.Value.Map(static held => held.Starts).IfNone(HashMap<Guid, PivotAction>());
                HashMap<Guid, PivotAction> starts = prior.TryAddRange(rows.Filter(row => !prior.ContainsKey(row.InstanceId))
                    .Map(static row => (row.InstanceId, new PivotAction(row))));
                _ = atomic(() => gesture.Value = Some((document, starts)));
                rows.Iter(row => row.Attributes.Pivot += offset);
                args.Handled = true;
                canvas.Invalidate();
            }

            IO<Unit> Nudge((KeyEventArgs Args, SizeF Direction, Document Document) key)
                => from allowed in enabled
                   from moved in when<IO>(allowed, Moved(key)).As()
                   select unit;

            IO<Unit> Moved((KeyEventArgs Args, SizeF Direction, Document Document) key)
                => from rows in IO.lift(() => Movable(key.Document, toSeq(key.Document.Objects.SelectedObjects)))
                   let offset = key.Args.Modifiers switch {
                       Keys.Shift when SnappingSettings.Current is { } settings => key.Direction * new SizeF(settings.HorizontalGapSize, settings.VerticalGapSize),
                       _ => key.Direction,
                   }
                   from moved in when<IO>(!rows.IsEmpty && offset != SizeF.Empty, IO.lift(() => Move(key.Document, rows, key.Args, offset))).As()
                   select unit;

            IO<Unit> end = gesture.Exchange(static _ => None).Bind(static held => held.Traverse(static nudge => DocumentEdit.Apply(
                nudge.Document, ("Nudge", nudge.Starts.Count is 1 ? "Object" : "Objects"),
                new DocumentEdit.Effect(actions => IO.lift(() => nudge.Starts.Values.Iter(action => actions.Add(action)))))).As()).Map(unit);
            return from released in Scopes.Released(end)
                   from changed in HostEvent.Of<EventHandler, EventArgs>(handler => canvas.DocumentChanged += handler, handler => canvas.DocumentChanged -= handler,
                       static deliver => (_, args) => deliver(args)).Within(_ => end)
                   from pressed in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyDown += handler, handler => canvas.KeyDown -= handler)
                       .Choose(args => from direction in Direction(args.Key)
                                       where !args.Handled && args.Modifiers is Keys.None or Keys.Shift && canvas.AllowedActions.AllowDrag
                                       from document in Optional(canvas.Document)
                                       select (Args: args, Direction: direction, Document: document))
                       .Within(Nudge)
                   from lifted in HostEvent.Of<KeyEventArgs>(handler => canvas.KeyUp += handler, handler => canvas.KeyUp -= handler)
                       .Within(args => when(Direction(args.Key).IsSome, end).As())
                   from lost in HostEvent.Of<EventArgs>(handler => canvas.LostFocus += handler, handler => canvas.LostFocus -= handler).Within(_ => end)
                   select unit;
        }).Bind(static attached => attached);

    private static Option<SizeF> Direction(Keys key)
        => key switch {
            Keys.Left => Some(new SizeF(-1f, 0f)),
            Keys.Right => Some(new SizeF(1f, 0f)),
            Keys.Up => Some(new SizeF(0f, -1f)),
            Keys.Down => Some(new SizeF(0f, 1f)),
            _ => None,
        };

    // --- [CONSTRAINTS]

    private sealed class Arrangement(Document document, Seq<IDocumentObject> rows, Seq<(PointF Pivot, RectangleF Bounds)> boxes, SnappingSettings settings) {
        private readonly Lazy<HashMap<Guid, int>> _places = new(() => toHashMap(rows.Map(static (row, at) => (row.InstanceId, at))));
        private readonly Seq<int> _indices = toSeq(Enumerable.Range(0, boxes.Count)).Strict();
        private readonly Func<LayoutAxis, Seq<(int A, int B)>> _pairs = memoUnsafe((LayoutAxis axis) => {
            int[] ordered = [.. Enumerable.Range(0, boxes.Count).OrderBy(at => axis.Rank(boxes[at].Bounds))];
            return toSeq(ordered.Index()).Choose(row => ordered.Skip(row.Index + 1)
                .Where(other => axis.Adjacent(boxes[row.Item].Bounds, boxes[other].Bounds))
                .Select(other => Some((A: row.Item, B: other))).FirstOrDefault()).Strict();
        });

        public Seq<PointF> Solve(Seq<ObjectPlacement> placements) {
            Lazy<Seq<Seq<int>>> layers = new(() => WireGraph.Of(document.Objects.Connectivity).Layers()
                .Map(layer => layer.Choose(_places.Value.Find).Strict()).Filter(static layer => !layer.IsEmpty).Strict());
            Func<Grid, Seq<PointF>> snapped = memoUnsafe((Grid grid) => boxes.Map(box => grid.Snap(box.Pivot).Point).Strict());
            Seq<float> x = Solved(LayoutAxis.Horizontal, placements, layers, snapped);
            Seq<float> y = Solved(LayoutAxis.Vertical, placements, layers, snapped);
            return x.Zip(y, static (left, top) => new PointF(left, top));
        }

        private Option<(int At, IParameterAttributes Ends)> End(Guid id)
            => from parameter in Optional(document.Objects.FindParameter(id))
               from ends in Optional(parameter.Attributes as IParameterAttributes)
               from at in _places.Value.Find(Connectivity.GetConnectiveId(parameter))
               select (at, ends);

        private Seq<float> Solved(LayoutAxis axis, Seq<ObjectPlacement> placements, Lazy<Seq<Seq<int>>> layers, Func<Grid, Seq<PointF>> snapped) {
            Seq<Variable> pivots = boxes.Map(static _ => new Variable()).Strict();
            float Coordinate(int at) => axis.Coordinate(boxes[at].Pivot);
            float Edge(int at, float fraction) => axis.Edge(boxes[at].Bounds, fraction);
            Expression Side(int at, float fraction) => pivots[at] + (Edge(at, fraction) - Coordinate(at));
            Expression Between(int a, int b) => Side(b, 0f) - Side(a, 1f);
            Constraint Kept(int at, double strength) => Constraint.Equal(pivots[at], Coordinate(at), strength);
            Seq<Constraint> Spaced(Seq<int> ordered, Option<int> gap)
                => gap.Match(
                    Some: size => ordered.Zip(ordered.Tail, (a, b) => Constraint.Equal(Between(a, b), size, Strength.Strong)),
                    None: () => ordered.Count switch {
                        > 2 => toSeq(ordered.Window(3, triple => Constraint.Equal(Between(triple[0], triple[1]), Between(triple[1], triple[2]), Strength.Strong)))
                            + Seq(Kept(ordered[0], Strength.Strong), Kept(ordered[^1], Strength.Strong)),
                        _ => [],
                    });

            Lazy<Seq<(Constraint Level, float Distance)>> levels = new(() => axis == LayoutAxis.Vertical
                ? toSeq(document.Objects.AllWires).Choose(wire =>
                    from source in End(wire.Source).Filter(static end => end.Ends.HasOutlet)
                    from target in End(wire.Target).Filter(static end => end.Ends.HasInlet)
                    where source.At != target.At
                    let delta = source.Ends.Outlet.Y - target.Ends.Inlet.Y
                    let offset = delta + Coordinate(target.At) - Coordinate(source.At)
                    select (Constraint.Equal(pivots[target.At] - pivots[source.At], offset, Strength.Medium), float.Abs(delta))).Strict()
                : []);
            Seq<Constraint> Aligned(float fraction) {
                Seq<float> edges = _indices.Map(at => Edge(at, fraction)).Strict();
                float position = float.Lerp(edges.Min(float.MaxValue), edges.Max(float.MinValue), fraction);
                return _indices.Map(at => Constraint.Equal(Side(at, fraction), position, Strength.Strong));
            }

            Seq<Constraint> Tidied() {
                Seq<(int A, int B)> adjacent = _pairs(axis);
                Seq<float> edges = s_edges.Filter(edge => edge.Align.Axis == axis.Key && settings.Rules.HasFlag(edge.Rule)).Map(static edge => edge.Align.Edge).Strict();
                return adjacent.Map(pair => Constraint.LessEqual(Side(pair.A, 1f), Side(pair.B, 0f), Strength.Required))
                    + (axis.SpacesGaps(settings) ? adjacent.Map(pair => Constraint.Equal(Between(pair.A, pair.B), axis.Gap(settings), Strength.Strong)) : [])
                    + _pairs(axis.Across).Choose(pair => edges
                        .Map(fraction => (Fraction: fraction, Delta: float.Abs(Edge(pair.A, fraction) - Edge(pair.B, fraction))))
                        .Filter(near => near.Delta <= settings.EdgeRadius).OrderBy(static near => near.Delta)
                        .Select(near => Some(Constraint.Equal(Side(pair.A, near.Fraction), Side(pair.B, near.Fraction), Strength.Strong))).FirstOrDefault())
                    + (settings.AlignWires ? levels.Value.Filter(row => row.Distance <= settings.WireRadius).Map(static row => row.Level) : []);
            }

            Seq<Constraint> constraints = placements.Bind<Constraint>(placement => placement switch {
                Align align when align.Axis == axis.Key => Aligned(align.Edge),
                Space space when space.Axis == axis.Key => Spaced(toSeq(_indices.OrderBy(at => Edge(at, 0f))), space.Gap),
                Align or Space => [],
                Level => levels.Value.Map(static row => row.Level),
                Tidy => Tidied(),
                Layered when axis == LayoutAxis.Horizontal => layers.Value.Zip(layers.Value.Tail, static (a, b) => (A: a, B: b, Boundary: new Variable()))
                    .Bind(row => row.A.Map(a => Constraint.LessEqual(Side(a, 1f), row.Boundary, Strength.Strong))
                        + row.B.Map(b => Constraint.GreaterEqual(Side(b, 0f) - row.Boundary, axis.Gap(settings), Strength.Strong)))
                    + layers.Value.Bind(layer => layer.Zip(layer.Tail, (a, b) => Constraint.Equal(Side(a, 0f), Side(b, 0f), Strength.Strong))),
                Layered => layers.Value.Bind(layer => Spaced(layer, Some(axis.Gap(settings)))),
                Frame frame => _indices.Bind(at => Seq(
                    Constraint.GreaterEqual(Side(at, 0f), axis.Edge(frame.Bounds, 0f), Strength.Strong),
                    Constraint.LessEqual(Side(at, 1f), axis.Edge(frame.Bounds, 1f), Strength.Strong))),
                Grid grid => snapped(grid).Map((point, at) => Constraint.Equal(pivots[at], axis.Coordinate(point), Strength.Strong)),
            }).Distinct().Strict();
            ForestDisjointSet<Variable> components = new(pivots.Count);
            constraints.Bind(static constraint => toSeq(constraint.Expression.Terms).Map(static term => term.Variable))
                .Distinct().Iter(components.MakeSet);
            constraints.Iter(constraint => {
                IReadOnlyList<Term> terms = constraint.Expression.Terms;
                toSeq(terms.Skip(1)).Iter(term => components.Union(terms[0].Variable, term.Variable));
            });
            ILookup<Variable, Constraint> groups = constraints.ToLookup(constraint => components.FindSet(constraint.Expression.Terms[0].Variable));
            Seq<int> involved = _indices.Filter(at => components.Contains(pivots[at])).Strict();
            toSeq(involved.GroupBy(at => components.FindSet(pivots[at]))).Iter(component => {
                int anchor = component.MinBy(at => (Coordinate(at), at));
                double weak = Strength.Weak / component.Count();
                Solver solver = new();
                toSeq(groups[component.Key]).Iter(solver.AddConstraint);
                toSeq(component).Iter(at => solver.AddConstraint(Kept(at, at == anchor ? Strength.Medium : weak)));
                solver.Solve();
            });
            return pivots.Map((pivot, at) => components.Contains(pivot) ? (float)pivot.Value : Coordinate(at)).Strict();
        }
    }
}
