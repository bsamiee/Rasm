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
using Rasm.Grasshopper.Doc;
using Rasm.RhinoCommon;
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

[RegularUnion]
public abstract partial record ObjectPlacement {
    public string Verb => Switch(
        align: static _ => "Align", space: static p => p.Gap.IsSome ? "Stack" : "Distribute", level: static _ => "Level",
        tidy: static _ => "Tidy", layered: static _ => "Layer", frame: static _ => "Frame", grid: static _ => "Snap");

    public Nomen Nomen => Switch(Verb,
        align: static (verb, p) => {
            string side = LayoutAxis.Get(p.Axis).Sides[int.Clamp(int.CreateSaturating(MathF.Round(p.Edge * 2f, MidpointRounding.ToEven)), 0, 2)];
            return new Nomen($"{verb} {CultureInfo.InvariantCulture.TextInfo.ToTitleCase(side)}", $"{verb} the selected objects to the {side}.");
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

    private static readonly Seq<(SnappingRule Rule, ObjectPlacement.Align Align)> s_edges = Seq(
        (SnappingRule.AlignLeftEdges, new ObjectPlacement.Align(Orientation.Horizontal, 0f)),
        (SnappingRule.AlignMiddles, new ObjectPlacement.Align(Orientation.Horizontal, 0.5f)),
        (SnappingRule.AlignRightEdges, new ObjectPlacement.Align(Orientation.Horizontal, 1f)),
        (SnappingRule.AlignTopEdges, new ObjectPlacement.Align(Orientation.Vertical, 0f)),
        (SnappingRule.AlignBottomEdges, new ObjectPlacement.Align(Orientation.Vertical, 1f)));

    public static Seq<Command> Commands
        => (s_edges.Map(static edge => (Func<SnappingSettings, ObjectPlacement>)(_ => edge.Align))
         + toSeq(LayoutAxis.Items).Bind(static axis => Seq<Func<SnappingSettings, ObjectPlacement>>(
             _ => new ObjectPlacement.Space(axis.Key, None),
             settings => new ObjectPlacement.Space(axis.Key, Some(axis.Gap(settings)))))
         + Seq<Func<SnappingSettings, ObjectPlacement>>(static _ => new ObjectPlacement.Level(), static _ => new ObjectPlacement.Tidy(), static _ => new ObjectPlacement.Layered()))
        .Map(static place => Chrome.Run(
            place(SnappingSettings.Default).Nomen,
            canvas => IO.lift(static () => SnappingSettings.Current).Bind(settings => Selected(place(settings))(canvas)),
            enabled: static canvas => canvas.Document is { Objects.SelectedCount: > 0 }));

    public static Func<Canvas, IO<Unit>> Selected(ObjectPlacement placement)
        => canvas =>
            from document in IO.lift(() => Conversions.Required(canvas.Document, subject: placement.Verb))
            from arranged in Arrange(document, toSeq(document.Objects.SelectedObjects).Map(static item => item.InstanceId), Seq(placement))
            select unit;

    // --- [NUDGES]

    private sealed record Nudge(Document Document, HashMap<Guid, PivotAction> Started);

    public static IO<Unit> Nudging(Canvas canvas, IO<bool> enabled) {
        return use(IO.lift(static () => Ref(Option<Nudge>.None)), Ended).Bind(gesture =>
            Subscriptions.On<KeyEventArgs>(h => canvas.KeyDown += h, h => canvas.KeyDown -= h).Within(args =>
                Direction(args.Key).Filter(_ => !args.Handled).Bind(direction => args.Modifiers switch {
                    Keys.None => Some(direction),
                    Keys.Shift => Some(direction * new SizeF(LayoutAxis.Horizontal.Gap(SnappingSettings.Current), LayoutAxis.Vertical.Gap(SnappingSettings.Current))),
                    _ => None,
                }).Match(
                    Some: offset => when(IO.lift(() => gesture.Value.Exists(held => !ReferenceEquals(held.Document, canvas.Document))), Ended(gesture)).As()
                        >> enabled.Bind(allowed => IO.lift(() => Move(gesture, args, offset, allowed))),
                    None: static () => unitIO))
            >> Subscriptions.On<KeyEventArgs>(h => canvas.KeyUp += h, h => canvas.KeyUp -= h).Within(args => when(Direction(args.Key).IsSome, Ended(gesture)).As())
            >> Subscriptions.On<EventArgs>(h => canvas.LostFocus += h, h => canvas.LostFocus -= h).Within(_ => Ended(gesture)));

        void Move(Ref<Option<Nudge>> gesture, KeyEventArgs args, SizeF offset, bool allowed)
            => Optional(canvas.Document).Filter(_ => allowed && canvas.AllowedActions.AllowDrag)
                .Map(static document => (Document: document, Rows: Rows(document, toSeq(document.Objects.SelectedObjects))))
                .Filter(static move => !move.Rows.IsEmpty)
                .Iter(move => {
                    _ = atomic(() => gesture.Swap(held => {
                        HashMap<Guid, PivotAction> started = held.Map(static nudge => nudge.Started).IfNone(HashMap<Guid, PivotAction>());
                        return Some(new Nudge(move.Document, started.TryAddRange(
                            move.Rows.Filter(row => !started.ContainsKey(row.InstanceId)).Map(static row => (row.InstanceId, new PivotAction(row))))));
                    }));
                    move.Rows.Iter(row => row.Attributes.Pivot += offset);
                    args.Handled = true;
                    canvas.Invalidate();
                });
    }

    private static Option<SizeF> Direction(Keys key)
        => key switch {
            Keys.Left => Some(new SizeF(-1f, 0f)),
            Keys.Right => Some(new SizeF(1f, 0f)),
            Keys.Up => Some(new SizeF(0f, -1f)),
            Keys.Down => Some(new SizeF(0f, 1f)),
            _ => None,
        };

    private static IO<Unit> Ended(Ref<Option<Nudge>> gesture)
        => from held in gesture.Exchange(static _ => None)
           from committed in held.Traverse(static nudge => DocumentEdits.Commit(nudge.Document, Named("Nudge", nudge.Started.Count), actions =>
               IO.lift(() => nudge.Started.Values.Iter(action => actions.Add(action))))).As()
           select unit;

    // --- [ARRANGEMENT]

    private sealed record Rule(Constraint Constraint, params Seq<int> Linked);

    public static IO<bool> Arrange(Document document, Seq<Guid> objects, Seq<ObjectPlacement> placements)
        => IO.lift(() => {
            Seq<IDocumentObject> rows = Rows(document, Conversions.Rows(objects.Map(document.Objects.Find))).Filter(static row => row.Attributes.Snappable).Strict();
            HashMap<Guid, int> places = toHashMap(rows.Map(static (row, at) => (row.InstanceId, at)));
            Seq<(PointF Pivot, RectangleF Bounds)> boxes = rows.Map(static row => (row.Attributes.Pivot, row.Attributes.AggregateBounds)).Strict();
            Memo<Seq<Seq<int>>> layers = memo(() =>
                WireGraph.Of(document.Objects.Connectivity).Layers().Map(layer => layer.Choose(id => places.Find(id)).Strict()).Filter(static layer => !layer.IsEmpty).Strict());
            Memo<Seq<(int Source, int Target, float Offset)>> levels = memo(() => toSeq(document.Objects.AllWires).Choose(wire =>
                from source in End(wire.Source).Filter(static end => end.Ends.HasOutlet)
                from target in End(wire.Target).Filter(static end => end.Ends.HasInlet)
                where source.At != target.At
                select (Source: source.At, Target: target.At, Offset: source.Ends.Outlet.Y - boxes[source.At].Pivot.Y - (target.Ends.Inlet.Y - boxes[target.At].Pivot.Y))).Strict());
            Func<LayoutAxis, Seq<(int A, int B)>> pairs = memoUnsafe((LayoutAxis axis) => {
                int[] ordered = [.. Enumerable.Range(0, boxes.Count).OrderBy(at => axis.Rank(boxes[at].Bounds))];
                return toSeq(ordered.Index()).Choose(row => ordered.Skip(row.Index + 1)
                    .Where(other => axis.Adjacent(boxes[row.Item].Bounds, boxes[other].Bounds)).Select(other => Some((A: row.Item, B: other))).FirstOrDefault()).Strict();
            });
            Seq<float> x = new Arrangement(LayoutAxis.Horizontal, boxes, SnappingSettings.Current, layers, levels, pairs).Solved(placements);
            Seq<float> y = new Arrangement(LayoutAxis.Vertical, boxes, SnappingSettings.Current, layers, levels, pairs).Solved(placements);
            return rows.Map((row, at) => (Object: row, Pivot: new PointF(x[at], y[at]))).Filter(static move => move.Pivot != move.Object.Attributes.Pivot).Strict();

            Option<(int At, IParameterAttributes Ends)> End(Guid id)
                => from parameter in Optional(document.Objects.FindParameter(id))
                   from ends in Optional(parameter.Attributes as IParameterAttributes)
                   from at in places.Find(Connectivity.GetConnectiveId(parameter))
                   select (at, ends);
        })
            .Bind(changed => changed.IsEmpty
                ? IO.pure(value: false)
                : DocumentEdits.Commit(document, Named(placements is [var single] ? single.Verb : "Arrange", changed.Count), actions => IO.lift(() => {
                    changed.Iter(move => actions.Add(new PivotAction(move.Object)));
                    changed.Iter(static move => move.Object.Attributes.Pivot = move.Pivot);
                    return true;
                })));

    private static Seq<IDocumentObject> Rows(Document document, Seq<IDocumentObject> items) {
        LanguageExt.HashSet<Guid> movable = toHashSet((items + Reachability.From(items, members => members.Bind(member => Children(document, member))))
            .Filter(member => Children(document, member).IsEmpty).Map(static member => member.InstanceId));
        return toSeq(document.Objects.Forwards).Filter(item => movable.Contains(item.InstanceId)).Strict();
    }

    private static Seq<IDocumentObject> Children(Document document, IDocumentObject member) => member switch {
        IPin pin => Optional(Pins.FindObject(pin, document)).Filter(target => Pins.BothAgree(pin, target)).ToSeq(),
        GroupObject group => toSeq(group.Content),
        _ => [],
    };

    private sealed record Arrangement(
        LayoutAxis Axis, Seq<(PointF Pivot, RectangleF Bounds)> Boxes, SnappingSettings Settings, Memo<Seq<Seq<int>>> Layers, Memo<Seq<(int Source, int Target, float Offset)>> Levels, Func<LayoutAxis, Seq<(int A, int B)>> Pairs) {

        // --- [SOLUTION]

        private readonly Seq<Variable> _pivots = Boxes.Map(static _ => new Variable()).Strict();

        private Seq<Rule> Aligned(float edge) {
            (float low, float high) = Places.Map(at => Edge(at, edge))
                .Fold((Low: float.MaxValue, High: float.MinValue), static (range, value) => (float.Min(range.Low, value), float.Max(range.High, value)));
            float coordinate = float.Lerp(low, high, edge);
            return Places.Map(at => new Rule(Constraint.Equal(Side(at, edge), coordinate, Strength.Strong), at));
        }

        public Seq<float> Solved(Seq<ObjectPlacement> placements) {
            Seq<Rule> rules = placements.Bind(placement => placement.Switch(this,
                align: static (held, p) => p.Axis == held.Axis.Key ? held.Aligned(p.Edge) : [],
                space: static (held, p) => p.Axis == held.Axis.Key ? held.Spaced(toSeq(held.Places.OrderBy(at => held.Edge(at, 0f))), p.Gap) : [],
                level: static (held, _) => held.Levelled(),
                tidy: static (held, _) => held.Tidied(),
                layered: static (held, _) => held.Axis == LayoutAxis.Horizontal ? held.Columns() : held.Layers.Value.Bind(layer => held.Spaced(layer, Some(held.Axis.Gap(held.Settings)))),
                frame: static (held, p) => held.Places.Bind(at => Seq(
                    new Rule(Constraint.GreaterEqual(held.Side(at, 0f), held.Axis.Edge(p.Bounds, 0f), Strength.Strong), at),
                    new Rule(Constraint.LessEqual(held.Side(at, 1f), held.Axis.Edge(p.Bounds, 1f), Strength.Strong), at))),
                grid: static (held, p) => held.Places.Map(at => {
                    p.Snaps.Snap(held.Boxes[at].Pivot.X, held.Boxes[at].Pivot.Y, out double x, out double y, out _);
                    return new Rule(Constraint.Equal(held._pivots[at], held.Axis.Coordinate(new PointF((float)x, (float)y)), Strength.Strong), at);
                }))).Strict();
            AdjacencyGraph<int, SEquatableEdge<int>> linked = rules.Bind(static rule => Paired(rule.Linked)).Map(static pair => new SEquatableEdge<int>(pair.A, pair.B)).ToAdjacencyGraph();
            linked.AddVertexRange(Places);
            Dictionary<int, int> components = [];
            _ = linked.WeaklyConnectedComponents(components);
            ILookup<int, Constraint> constraints = rules.ToLookup(rule => components[rule.Linked[0]], static rule => rule.Constraint);
            toSeq(components.GroupBy(static row => row.Value, static row => row.Key)).Iter(component => {
                int anchor = component.MinBy(at => (Coordinate(at), at));
                double weak = Strength.Weak / component.Count();
                Solver solver = new();
                toSeq(constraints[component.Key].Concat(component.Select(at => Kept(at, at == anchor ? Strength.Medium : weak)))).Iter(solver.AddConstraint);
                solver.Solve();
            });
            return _pivots.Map(static pivot => (float)pivot.Value).Strict();
        }

        // --- [CONSTRAINTS]

        private Seq<Rule> Spaced(Seq<int> ordered, Option<int> gap)
            => gap.Match(
                Some: size => Paired(ordered).Map(pair => new Rule(Constraint.Equal(Between(pair.A, pair.B), size, Strength.Strong), pair.A, pair.B)),
                None: () => toSeq(ordered.Window(3, static triple => (A: triple[0], B: triple[1], C: triple[2])))
                    .Map(triple => new Rule(Constraint.Equal(Between(triple.A, triple.B), Between(triple.B, triple.C), Strength.Strong), triple.A, triple.B, triple.C))
                    + (ordered.Count > 2 ? Seq(ordered.Head, ordered.Last).Somes() : []).Map(end => new Rule(Kept(end, Strength.Strong), end)));

        private Seq<Rule> Levelled()
            => Axis == LayoutAxis.Vertical
                ? Levels.Value.Map(wire => new Rule(Constraint.Equal(_pivots[wire.Target] - _pivots[wire.Source], wire.Offset, Strength.Medium), wire.Source, wire.Target))
                : [];

        private Seq<Rule> Tidied()
            => Pairs(Axis).Map(pair => new Rule(Constraint.LessEqual(Side(pair.A, 1f), Side(pair.B, 0f), Strength.Required), pair.A, pair.B))
            + (Axis.SpacesGaps(Settings) ? Pairs(Axis).Map(pair => new Rule(Constraint.Equal(Between(pair.A, pair.B), Axis.Gap(Settings), Strength.Strong), pair.A, pair.B)) : [])
            + (from pair in Pairs(Axis == LayoutAxis.Horizontal ? LayoutAxis.Vertical : LayoutAxis.Horizontal)
               from edge in toSeq(s_edges.Filter(edge => edge.Align.Axis == Axis.Key && Settings.Rules.HasFlag(edge.Rule))
                   .Map(edge => (Fraction: edge.Align.Edge, Delta: Math.Abs(Edge(pair.A, edge.Align.Edge) - Edge(pair.B, edge.Align.Edge))))
                   .Filter(near => near.Delta <= Settings.EdgeRadius).OrderBy(static near => near.Delta).Take(1))
               select new Rule(Constraint.Equal(Side(pair.A, edge.Fraction), Side(pair.B, edge.Fraction), Strength.Strong), pair.A, pair.B))
            + (Settings.AlignWires ? Levelled() : []);

        private Seq<Rule> Columns()
            => Paired(Layers.Value).Bind(adjacent => {
                Variable boundary = new();
                return adjacent.A.Map(a => new Rule(Constraint.LessEqual(Side(a, 1f), boundary, Strength.Strong), a, adjacent.B[0]))
                    + adjacent.B.Map(b => new Rule(Constraint.GreaterEqual(Side(b, 0f) - boundary, Axis.Gap(Settings), Strength.Strong), adjacent.A[0], b));
            }) + Layers.Value.Bind(Paired).Map(pair => new Rule(Constraint.Equal(Side(pair.A, 0f), Side(pair.B, 0f), Strength.Strong), pair.A, pair.B));

        private static Seq<(T A, T B)> Paired<T>(Seq<T> ordered) => ordered.Zip(ordered.Tail, static (a, b) => (a, b)).Strict();

        // --- [TERMS]

        private Seq<int> Places => toSeq(Enumerable.Range(0, Boxes.Count));

        private float Coordinate(int at) => Axis.Coordinate(Boxes[at].Pivot);

        private float Edge(int at, float fraction) => Axis.Edge(Boxes[at].Bounds, fraction);

        private Expression Side(int at, float fraction) => _pivots[at] + (Edge(at, fraction) - Coordinate(at));

        private Expression Between(int a, int b) => Side(b, 0f) - Side(a, 1f);

        private Constraint Kept(int at, double strength) => Constraint.Equal(_pivots[at], Coordinate(at), strength);
    }

    // --- [MOVES]

    private static VerbNoun Named(string verb, int count) => new(verb, count is 1 ? "Object" : "Objects");
}
