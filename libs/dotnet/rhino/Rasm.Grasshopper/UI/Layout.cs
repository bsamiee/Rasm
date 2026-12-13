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

[RegularUnion]
public abstract partial record ObjectPlacement {
    public string Verb => Switch(
        align: static _ => "Align", space: static p => p.Gap.IsSome ? "Stack" : "Distribute", level: static _ => "Level",
        tidy: static _ => "Tidy", layered: static _ => "Layer", frame: static _ => "Frame", grid: static _ => "Snap");

    public Nomen Nomen => Switch(Verb,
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
            Subscriptions.Inline<KeyEventArgs>(h => canvas.KeyDown += h, h => canvas.KeyDown -= h).Attach(args =>
               Direction(args.Key).Filter(_ => !args.Handled).Bind(direction => args.Modifiers switch {
                   Keys.None => Some(direction),
                   Keys.Shift => Some(direction * new SizeF(LayoutAxis.Horizontal.Gap(SnappingSettings.Current), LayoutAxis.Vertical.Gap(SnappingSettings.Current))),
                   _ => None,
               }).Match(
                   Some: offset => when(IO.lift(() => gesture.Value.Exists(held => !ReferenceEquals(held.Document, canvas.Document))), Ended(gesture)).As()
                       >> enabled.Bind(allowed => IO.lift(() => Move(gesture, args, offset, allowed))),
                   None: static () => unitIO))
            >> Subscriptions.Inline<KeyEventArgs>(h => canvas.KeyUp += h, h => canvas.KeyUp -= h).Attach(args => when(Direction(args.Key).IsSome, Ended(gesture)).As())
            >> Subscriptions.Inline<EventArgs>(h => canvas.LostFocus += h, h => canvas.LostFocus -= h).Attach(_ => Ended(gesture)));

        void Move(Ref<Option<Nudge>> gesture, KeyEventArgs args, SizeF offset, bool allowed)
            => Optional(canvas.Document).Filter(_ => allowed && canvas.AllowedActions.AllowDrag)
                .Map(static document => (Document: document, Rows: Rows(document, toHashSet(toSeq(document.Objects.SelectedObjects).Bind(item => Movable(document, item))))))
                .Filter(static move => !move.Rows.IsEmpty)
                .Iter(move => {
                    Option<Nudge> begun = gesture.Value;
                    Seq<(Guid, PivotAction)> saved = move.Rows.Filter(row => !begun.Exists(nudge => nudge.Started.ContainsKey(row.InstanceId)))
                        .Map(static row => (row.InstanceId, new PivotAction(row))).Strict();
                    Conversions.Present(!saved.IsEmpty, saved).Iter(snapshots => atomic(() =>
                        gesture.Swap(held => Some(new Nudge(move.Document, held.Map(static nudge => nudge.Started).IfNone(HashMap<Guid, PivotAction>()).TryAddRange(snapshots))))));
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

    private sealed record WireLevel(Guid Source, Guid Target, float Offset);

    public static IO<bool> Arrange(Document document, Seq<Guid> objects, Seq<ObjectPlacement> placements)
        => IO.lift(() => {
            Seq<IDocumentObject> rows = Rows(document, toHashSet(objects.Choose(id => Optional(document.Objects.Find(id))).Bind(item => Movable(document, item))))
                .Filter(static row => row.Attributes.Snappable).Strict();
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
            return rows.Map(row => (Object: row, Pivot: new PointF(x[row.InstanceId], y[row.InstanceId]))).Filter(static move => move.Pivot != move.Object.Attributes.Pivot).Strict();

            HashMap<Guid, float> Along(LayoutAxis axis, Memo<Seq<WireLevel>> wired)
                => new Arrangement(axis, rows, toHashMap(rows.Map(static row => (row.InstanceId, new Variable()))), SnappingSettings.Current, layers, wired).Solved(placements);
        })
            .Bind(changed => changed.IsEmpty
                ? IO.pure(value: false)
                : DocumentEdits.Commit(document, Named(placements is [var single] ? single.Verb : "Arrange", changed.Count), actions => IO.lift(() => {
                    changed.Iter(move => actions.Add(new PivotAction(move.Object)));
                    changed.Iter(static move => move.Object.Attributes.Pivot = move.Pivot);
                    return true;
                })));

    private static Seq<Guid> Movable(Document document, IDocumentObject item) {
        return item.Cons(Traversals.Reached(Seq(item), Children)).Filter(member => Children(member).IsEmpty).Map(static member => member.InstanceId).Strict();

        Seq<IDocumentObject> Children(IDocumentObject member) => member switch {
            IPin pin => Optional(Pins.FindObject(pin, document)).Filter(target => Pins.BothAgree(pin, target)).ToSeq(),
            GroupObject group => toSeq(group.Content),
            _ => [],
        };
    }

    private static Seq<IDocumentObject> Rows(Document document, HashSet<Guid> objects)
        => toSeq(document.Objects.Forwards).Filter(item => objects.Contains(item.InstanceId)).Strict();

    private sealed record Arrangement(
        LayoutAxis Axis, Seq<IDocumentObject> Rows, HashMap<Guid, Variable> Pivots, SnappingSettings Settings, Memo<Seq<Seq<IDocumentObject>>> Layers, Memo<Seq<WireLevel>> Levels) {

        // --- [SOLUTION]

        private sealed record Rule(Constraint Constraint, Seq<Guid> Linked);

        public HashMap<Guid, float> Solved(Seq<ObjectPlacement> placements) {
            Seq<Rule> rules = placements.Bind(placement => placement.Switch(this,
                align: static (held, p) => p.Axis != held.Axis.Key ? [] : held.Rows.Map(row => held.Edge(row, p.Edge))
                    .Fold((Low: float.MaxValue, High: float.MinValue), static (range, value) => (float.Min(range.Low, value), float.Max(range.High, value))) switch {
                        var range => held.Rows.Map(row => new Rule(Constraint.Equal(held.Side(row, p.Edge), range.Low + ((range.High - range.Low) * p.Edge), Strength.Strong), [])),
                    },
                space: static (held, p) => p.Axis == held.Axis.Key ? held.Spaced(toSeq(held.Rows.OrderBy(row => held.Edge(row, 0f))), p.Gap) : [],
                level: static (held, _) => held.Levelled(),
                tidy: static (held, _) => held.Pairs(held.Axis) switch {
                    var along => along.Map(pair => Linked(Constraint.LessEqual(held.Side(pair.A, 1f), held.Side(pair.B, 0f), Strength.Required), pair.A, pair.B))
                        + along.Filter(_ => held.Axis.SpacesGaps(held.Settings)).Map(pair => Linked(Constraint.Equal(held.Between(pair.A, pair.B), held.Axis.Gap(held.Settings), Strength.Strong), pair.A, pair.B))
                        + held.Pairs(held.Axis == LayoutAxis.Horizontal ? LayoutAxis.Vertical : LayoutAxis.Horizontal).Choose(pair => (s_edges
                            .Filter(edge => edge.Align.Axis == held.Axis.Key && held.Settings.Rules.HasFlag(edge.Rule))
                            .Map(edge => (Fraction: edge.Align.Edge, Delta: Math.Abs(held.Edge(pair.A, edge.Align.Edge) - held.Edge(pair.B, edge.Align.Edge))))
                            .Filter(candidate => candidate.Delta <= held.Settings.EdgeRadius)
                            .Strict() switch {
                                { IsEmpty: true } => None,
                                var near => Some(near.MinBy(static candidate => candidate.Delta).Fraction),
                            })
                            .Map(edge => Linked(Constraint.Equal(held.Side(pair.A, edge), held.Side(pair.B, edge), Strength.Strong), pair.A, pair.B)))
                        + (held.Settings.AlignWires ? held.Levelled() : []),
                },
                layered: static (held, _) => held.Axis == LayoutAxis.Horizontal
                    ? toSeq(held.Layers.Value.Window(2, static window => (Left: window[0], Right: window[1]))).Bind(adjacent => new Variable() switch {
                        var boundary => adjacent.Left.Map(a => Linked(Constraint.LessEqual(held.Side(a, 1f), boundary, Strength.Strong), a, adjacent.Right[0]))
                            + adjacent.Right.Map(b => Linked(Constraint.GreaterEqual(held.Side(b, 0f) - boundary, held.Axis.Gap(held.Settings), Strength.Strong), adjacent.Left[0], b)),
                    })
                      + (from layer in held.Layers.Value
                         from neighbours in toSeq(layer.Window(2, static window => (A: window[0], B: window[1])))
                         select Linked(Constraint.Equal(held.Side(neighbours.A, 0f), held.Side(neighbours.B, 0f), Strength.Strong), neighbours.A, neighbours.B))
                    : held.Layers.Value.Bind(layer => held.Spaced(layer, Some(held.Axis.Gap(held.Settings)))),
                frame: static (held, p) => held.Rows.Bind(row => Seq(
                    new Rule(Constraint.GreaterEqual(held.Side(row, 0f), held.Axis.Edge(p.Bounds, 0f), Strength.Strong), []),
                    new Rule(Constraint.LessEqual(held.Side(row, 1f), held.Axis.Edge(p.Bounds, 1f), Strength.Strong), []))),
                grid: static (held, p) => held.Rows.Map(row => {
                    p.Snaps.Snap(row.Attributes.Pivot.X, row.Attributes.Pivot.Y, out double x, out double y, out _);
                    return new Rule(Constraint.Equal(held.Pivots[row.InstanceId], held.Axis.Coordinate(new PointF((float)x, (float)y)), Strength.Strong), []);
                }))).Strict();
            AdjacencyGraph<Guid, SEquatableEdge<Guid>> linked = rules.Bind(static rule => toSeq(rule.Linked.Window(2, static pair => new SEquatableEdge<Guid>(pair[0], pair[1])))).ToAdjacencyGraph();
            linked.AddVertexRange(Rows.Map(static row => row.InstanceId));
            HashMap<Guid, (float Coordinate, int Order)> ranks = toHashMap(Rows.Map((row, index) => (row.InstanceId, (Axis.Coordinate(row.Attributes.Pivot), index))));
            HashMap<Guid, double> strengths = toHashMap(
                from component in toSeq(linked.CondensateWeaklyConnected<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>().Vertices)
                let anchor = component.Vertices.MinBy(vertex => ranks[vertex])
                from vertex in toSeq(component.Vertices)
                select (vertex, vertex == anchor ? Strength.Medium : Strength.Weak / component.VertexCount));
            Solver solver = new();
            rules.Map(static rule => rule.Constraint).Concat(Rows.Map(row => Kept(row, strengths[row.InstanceId]))).Iter(solver.AddConstraint);
            solver.Solve();
            return Pivots.Map(static pivot => (float)pivot.Value);
        }

        // --- [CONSTRAINTS]

        private Seq<Rule> Spaced(Seq<IDocumentObject> ordered, Option<int> gap)
            => gap.Match(
                Some: size => toSeq(ordered.Window(2, static pair => (A: pair[0], B: pair[1]))).Map(pair => Linked(Constraint.Equal(Between(pair.A, pair.B), size, Strength.Strong), pair.A, pair.B)),
                None: () => toSeq(ordered.Window(3, static triple => (A: triple[0], B: triple[1], C: triple[2])))
                    .Map(triple => Linked(Constraint.Equal(Between(triple.A, triple.B), Between(triple.B, triple.C), Strength.Strong), triple.A, triple.B, triple.C))
                    + (ordered.Count > 2 ? Seq(ordered.Head, ordered.Last).Somes() : []).Map(end => new Rule(Kept(end, Strength.Strong), [])));

        private Seq<Rule> Levelled()
            => Levels.Value.Map(wire => new Rule(Constraint.Equal(Pivots[wire.Target] - Pivots[wire.Source], wire.Offset, Strength.Medium), Seq(wire.Source, wire.Target)));

        private Seq<(IDocumentObject A, IDocumentObject B)> Pairs(LayoutAxis axis) {
            Seq<(IDocumentObject Object, RectangleF Bounds, (float Rank, int Order) Precedence)> boxes = Rows
                .Map((row, index) => row.Attributes.AggregateBounds switch { var bounds => (row, bounds, (axis.Rank(bounds), index)) }).Strict();
            (IDocumentObject Object, RectangleF Bounds, (float Rank, int Order) Precedence)[] ordered = [.. boxes.OrderBy(static row => row.Precedence)];
            return boxes.Choose(a => Optional(ordered.FirstOrDefault(b => b.Precedence.CompareTo(a.Precedence) > 0 && axis.Adjacent(a.Bounds, b.Bounds)).Object)
                .Map(b => (a.Object, b))).Strict();
        }

        // --- [TERMS]

        private float Edge(IDocumentObject row, float fraction) => Axis.Edge(row.Attributes.AggregateBounds, fraction);

        private Expression Side(IDocumentObject row, float fraction) => Pivots[row.InstanceId] + (Edge(row, fraction) - Axis.Coordinate(row.Attributes.Pivot));

        private Expression Between(IDocumentObject a, IDocumentObject b) => Side(b, 0f) - Side(a, 1f);

        private Constraint Kept(IDocumentObject row, double strength) => Constraint.Equal(Pivots[row.InstanceId], Axis.Coordinate(row.Attributes.Pivot), strength);

        private static Rule Linked(Constraint constraint, params Seq<IDocumentObject> objects) => new(constraint, objects.Map(static row => row.InstanceId));
    }

    // --- [MOVES]

    private static VerbNoun Named(string verb, int count) => new(verb, count is 1 ? "Object" : "Objects");
}
