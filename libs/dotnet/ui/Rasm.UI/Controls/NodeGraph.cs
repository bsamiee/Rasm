using System.Numerics;
using GraphShape.Algorithms.Layout;
using QuikGraph;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Port(Key Key, DataSeries Type) {
    public Option<string> Name { get; init; }
    public bool Many { get; init; }
}

public readonly record struct Socket(Key Node, Key Port);

public readonly record struct Wire(Socket From, Socket To);

public closed record NodeFrame(Key Key, string Title) {
    public sealed record Members(Key Key, string Title, Seq<Key> Nodes) : NodeFrame(Key, Title);

    public sealed record Bounds(Key Key, string Title, SKRect Frame) : NodeFrame(Key, Title);

    internal Option<SKRect> Framed(HashMap<Key, SKRect> boxes, float margin)
        => this switch {
            Members members => Enclosing(members.Nodes.Choose(boxes.Find), margin),
            Bounds bounds => Some(bounds.Frame.Standardized),
        };

    internal static Option<SKRect> Enclosing(Seq<SKRect> boxes, float margin) => boxes.Head.Map(first => SKRect.Inflate(boxes.Tail.Fold(first, SKRect.Union), margin, margin));
}

public sealed record GraphNode(Key Key, string Title) {
    public Seq<Port> Inputs { get; init; }
    public Seq<Port> Outputs { get; init; }
    public Option<View> Face { get; init; }
    public Option<Icon> Icon { get; init; }
    public HashSet<StyleState> States { get; init; }
}

public sealed record NodeGraph(Seq<GraphNode> Nodes, Vector2 Cell, Part.Navigate Navigation) : View.Component {

    // --- [STATE]

    private static readonly Key s_positions = new Key.Named(nameof(Positions));
    private static readonly Seq<View> s_gridlines = toSeq(PhysicalAxis.Items).Bind(static along => Seq<View>(
        new View.Mark(new Figure.Grid(along) { Major = false }) { Style = new(StyleRole.GridFine) },
        new View.Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) }));
    private static readonly Seq<StyleState> s_signals = [StyleState.Refused, StyleState.Warning, StyleState.Good];

    public Option<Bound<HashMap<Key, Vector2>>> Positions { get; init; }
    public Option<Bound<Seq<Wire>>> Wires { get; init; }
    public Seq<NodeFrame> Frames { get; init; }
    public PhysicalAxis Flow { get; init; } = PhysicalAxis.Horizontal;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Bound<Option<Socket>>> Hovered { get; init; }
    public Func<Port, Port, bool> Accepts { get; init; } = static (output, input) => output.Type.Ordinal == input.Type.Ordinal;
    public Option<Marquee> Marquee { get; init; }
    public bool Snaps { get; init; }
    public bool Minimap { get; init; }
    public Option<Interpolation> Curve { get; init; }

    private PlotPlane Plane => Navigation.Plane.Value.IfNone(() => Navigation.Plane.Default.IfNone(PlotPlane.Cartesian.Unit));

    private Seq<Wire> Wired => Wires.Bind(static wires => wires.Value).IfNone([]);

    private Selection Selected => Chosen.Bind(static chosen => chosen.Value).IfNone(Selection.Unselected);

    private Option<Socket> Hovering => Hovered.Bind(static hovered => hovered.Value).Bind(identity);

    // --- [LAYOUT]

    public HashMap<Key, Vector2> Layered
        => Laid(new SugiyamaLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>>(
            Nodes.Map(static node => node.Key).ToBidirectionalGraph(key => Edges.Filter(edge => edge.Source == key), allowParallelEdges: false),
            Nodes.ToDictionary(static node => node.Key, node => new GraphShape.Size(Size(node).X, Size(node).Y)),
            new SugiyamaLayoutParameters { Direction = Flow.Map(horizontal: LayoutDirection.LeftToRight, vertical: LayoutDirection.TopToBottom), LayerGap = Flow.Of(Cell), SliceGap = Cell.Y }) {
            Rand = new Random(0),
        });

    private Seq<SEquatableEdge<Key>> Edges
        => toSeq(Wired.Map(static wire => new SEquatableEdge<Key>(wire.From.Node, wire.To.Node))
            .Filter(edge => edge.Source != edge.Target && Nodes.Exists(node => node.Key == edge.Source) && Nodes.Exists(node => node.Key == edge.Target)).Distinct());

    private HashMap<Key, Vector2> Laid(SugiyamaLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> layout) => Positioned(layout, fun(layout.Compute)());

    private HashMap<Key, Vector2> Positioned(SugiyamaLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> layout, Unit _)
        => toHashMap(toSeq(layout.VerticesPositions).Choose(held => Nodes.Find(node => node.Key == held.Key).Map(node =>
            (held.Key, Cornered(new Vector2((float)held.Value.X, (float)held.Value.Y) - Size(node) / 2f, Size(node))))));

    private Vector2 Cornered(Vector2 corner, Vector2 size) => new(Directed(PhysicalAxis.Horizontal, corner.X, size.X), Directed(PhysicalAxis.Vertical, corner.Y, size.Y));

    // --- [DRAWING]

    public override View Drawn(Context context) => Placed(Arranged);

    private HashMap<Key, Vector2> Arranged
        => Positions.Bind(static positions => positions.Value).Filter(held => Nodes.ForAll(node => held.ContainsKey(node.Key))).IfNone(() => Layered.AddOrUpdateRange(Positions.Bind(static positions => positions.Value).IfNone([]).AsIterable()));

    private View Placed(HashMap<Key, Vector2> positions)
        => Linked(positions, Nodes.Map(node => (Node: node, Box: SKRect.Create(positions.Find(node.Key).IfNone(Vector2.Zero), new SKSize(Size(node).X, Size(node).Y)))).Strict());

    private View Linked(HashMap<Key, Vector2> positions, Seq<(GraphNode Node, SKRect Box)> placed)
        => Canvas(positions, placed, placed.Bind(held => Slots(held.Node, held.Box)).Strict());

    private View Canvas(HashMap<Key, Vector2> positions, Seq<(GraphNode Node, SKRect Box)> placed, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots)
        => Framed(positions, placed, slots, Frames.Choose(frame => frame.Framed(toHashMap(placed.Map(static held => (held.Node.Key, held.Box))), Cell.Y).Map(box => (Frame: frame, Box: box))).Strict());

    private View Framed(HashMap<Key, Vector2> positions, Seq<(GraphNode Node, SKRect Box)> placed, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots,
        Seq<(NodeFrame Frame, SKRect Box)> frames)
        => Viewed(Navigation with { Plane = Navigation.Plane with { Default = Fitted(placed.Map(static held => held.Box) + frames.Map(static held => held.Box)) || Navigation.Plane.Default } },
            placed, slots, frames, positions);

    private View Viewed(Part.Navigate navigation, Seq<(GraphNode Node, SKRect Box)> placed, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots,
        Seq<(NodeFrame Frame, SKRect Box)> frames, HashMap<Key, Vector2> positions)
        => new View.Layers(
            new View.Plotted(Plane, new Pinned(Plane.Center, Dragged(placed, slots, frames, positions))) {
                Style = new(StyleRole.Well),
                Behavior = Behavior.None with { Part = navigation },
                Spoken = Accessible.Derived with { Role = AccessRole.Group },
            }.Grown,
            new View.Stack(PhysicalAxis.Vertical,
                Seq<View>(new View.Stack(PhysicalAxis.Horizontal, navigation.Zooms) { Align = new UnitPoint(Fraction.MaxValue, Fraction.MinValue) }.Stretched(PhysicalAxis.Horizontal), new View.Layers().Grown)
                + (Minimap ? Seq<View>(new View.Stack(PhysicalAxis.Horizontal, navigation.Overview(placed.Choose(held => Figure.Region.Spanning(held.Box.Left, held.Box.Right, held.Box.Top, held.Box.Bottom)
                    .Map(region => (View)new View.Mark(region) { Style = new(StyleRole.Card) { States = Selected.Holds(held.Node.Key) ? [StyleState.Chosen] : [] } })))) {
                    Style = new(StyleRole.Hud),
                    Align = new UnitPoint(Fraction.MaxValue, Fraction.MaxValue),
                }.Stretched(PhysicalAxis.Horizontal)) : [])).Grown).Grown;

    private View Dragged(Seq<(GraphNode Node, SKRect Box)> placed, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots,
        Seq<(NodeFrame Frame, SKRect Box)> frames, HashMap<Key, Vector2> positions)
        => new Part.Drag<HashMap<Key, Vector2>>(Positions.IfNone(() => new Bound<HashMap<Key, Vector2>>(s_positions, nameof(Positions), Some(positions), static _ => unitIO)), Gripped) {
            Chosen = Chosen,
            Marquee = Marquee,
            Snaps = Snaps,
            Face = (key, _) => placed.Find(held => held.Node.Key == key).Map(held => Faced(held.Node, slots.Filter(slot => slot.Socket.Node == key))).IfNone(() => new View.Layers()),
        }.Drawn(Plane, s_gridlines
            + frames.Map(static held => (View)new View.Stack(PhysicalAxis.Vertical, new View.Text(held.Frame.Title) { Role = TypeRole.Note, Layout = new TextLayout { MaxLines = 1 } }) {
                Key = held.Frame.Key,
                Style = new(StyleRole.Group),
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = held.Frame.Title },
            })
            + Wired.Choose(wire => from start in slots.Find(slot => slot.Socket == wire.From && slot.Output)
                                   from end in slots.Find(slot => slot.Socket == wire.To)
                                   select (View)Line(start.Anchor, end.Anchor, start.Port.Type, Selected.Holds(wire.From.Node) || Selected.Holds(wire.To.Node) || Hovering.Exists(socket => socket == wire.From || socket == wire.To) ? [StyleState.Highlighted] : []))) with {
            Behavior = Behavior.None with { Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) => Detached(transfer, slots, wires))) },
        };

    private Grips<HashMap<Key, Vector2>> Gripped
        => new(held => Nodes.Choose(node => held.Find(node.Key).Map(at => new Grip(node.Key, at))),
            (held, targets, _) => (Positions.Exists(static positions => positions.Settable) ? targets.Fold(held, static (moved, target) => moved.AddOrUpdate(target.Key, target.At)) : held, []));

    // --- [FACES]

    private View Faced(GraphNode node, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots)
        => new View.Fitted(Detailed(node, Ported(slots)), new View.Layers(Seq(Header(node)) + Ported(slots)), new View.Layers(Ported(slots))) {
            Along = PhysicalAxis.Vertical,
            Style = new(StyleRole.Card) { States = Selected.Holds(node.Key) ? node.States.TryAdd(StyleState.Chosen) : node.States },
            Spoken = Accessible.Derived with { Label = node.Title },
        };

    private View Detailed(GraphNode node, Seq<View> ports)
        => new View.Layers(Seq(node.Face.IfNone(() => Labeled(node, Fraction.Clamped(1f / Rows(node))))) + ports);

    private View Labeled(GraphNode node, Fraction share)
        => new View.Stack(PhysicalAxis.Vertical, Seq(Header(node) with { Sizing = BoxSizing.Content with { Height = new Sizing.Share(share) } })
            + toSeq(Enumerable.Range(0, Rows(node) - 1)).Map(index => (View)new View.Stack(PhysicalAxis.Horizontal, Labeled(node.Inputs.At(index), TextAlignment.Left), Labeled(node.Outputs.At(index), TextAlignment.Right)) {
                Style = new(StyleRole.ListRow),
                Sizing = BoxSizing.Content with { Height = new Sizing.Share(share) },
            }));

    private View Header(GraphNode node)
        => new View.Stack(PhysicalAxis.Horizontal,
            node.Icon.Map(static icon => (View)new View.Glyph(icon)).ToSeq()
            + Seq<View>(new View.Text(node.Title) { Role = TypeRole.Label, Layout = new TextLayout { MaxLines = 1 }, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }.Stretched(PhysicalAxis.Horizontal))
            + Status(node.States).ToSeq()) {
            Style = new(StyleRole.Header),
        };

    private static Option<View> Status(HashSet<StyleState> states)
        => states.Contains(StyleState.Busy)
            ? Some<View>(new ProgressIndicator(new Progress.Waiting()) { Form = ProgressStyle.Ring })
            : s_signals.Find(states.Contains).Map(static signal => (View)new View.Layers { Style = new(StyleRole.Status) { States = [signal] } });

    private static View Labeled(Option<Port> port, TextAlignment alignment)
        => port.Bind(static held => held.Name).Map(name => (View)new View.Text(name) { Layout = new TextLayout { MaxLines = 1, Alignment = alignment } }).IfNone(static () => new View.Layers()).Stretched(PhysicalAxis.Horizontal);

    private Seq<View> Ported(Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots)
        => Seq<View>(new View.Plotted(PlotPlane.Cartesian.Unit, slots.Map(slot => new Pinned(slot.Unit, Socketed(slot, slots)))).Grown);

    private View Socketed((Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor) slot, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots)
        => new View.Layers {
            Key = slot.Socket.Port,
            Style = new(StyleRole.Port) { Series = slot.Port.Type, States = Hovering == Some(slot.Socket) ? [StyleState.Highlighted] : [] },
            Behavior = Behavior.None with {
                Part = new Part.Choose([slot.Socket.Port], Pressing(slot.Socket)) { Hovered = Hovered.Map<Func<Option<Key>, IO<Unit>>>(hovered => over => hovered.Write(EditPhase.Preview, over.Map(_ => slot.Socket))) },
                Lift = Wires.Filter(static wires => wires.Settable).Map(_ => Lift.Of(ports => new Transfer.Keys(ports.Map(port => Seq(slot.Socket.Node, port)))) with {
                    Preview = slots.Find(held => held.Socket == Attached(slot.Socket, slots).Head.Map(static wire => wire.From).IfNone(slot.Socket))
                        .Map<Func<Vector2, View>>(start => pointer => Line(start.Anchor, pointer, slot.Port.Type, [])),
                }),
                Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) =>
                    Source(transfer).Bind(source => Rewired(source, slot.Socket, slots)).Map(rewired => wires.Write(EditPhase.Commit, rewired)).ToFin(Fault.Of(UIReason.Unfit, transfer)))),
            },
            Spoken = Accessible.Derived with { Label = slot.Port.Name },
        };

    private Bound<Selection> Pressing(Socket socket)
        => new(socket.Port, socket.Port.Identifier, Some<Selection>(new Selection.One(None)),
            edit => Chosen.Filter(static chosen => chosen.Settable).Map(chosen => chosen.Write(edit.Phase, Selected.Navigated(Nodes.Map(static node => node.Key), socket.Node, extend: false))).IfNone(unitIO)) {
            Settable = Chosen.Exists(static chosen => chosen.Settable),
        };

    // --- [WIRES]

    private View.Mark Line(Vector2 start, Vector2 end, DataSeries type, HashSet<StyleState> marks)
        => new(new Figure.Path([start, end]) { Interpolation = Curve.IfNone(() => Flow.Map(horizontal: Interpolation.BumpX, vertical: Interpolation.BumpY)) }) {
            Style = new(StyleRole.Wire) { Series = type, States = marks },
        };

    private Option<Seq<Wire>> Rewired(Socket source, Socket target, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots)
        => from wire in Attached(source, slots).Head.Filter(_ => slots.Exists(slot => slot.Socket == target && !slot.Output)).Map(held => new Wire(held.From, target))
               || Some(slots.Exists(slot => slot.Socket == source && slot.Output) ? new Wire(source, target) : new Wire(target, source))
           from output in slots.Find(slot => slot.Socket == wire.From && slot.Output)
           from input in slots.Find(slot => slot.Socket == wire.To && !slot.Output)
           where Accepts(output.Port, input.Port) && !Wired.Exists(held => held == wire)
           select Wired.Filter(held => !Attached(source, slots).Exists(moved => moved == held) && (input.Port.Many || held.To != wire.To)).Add(wire);

    private Fin<IO<Unit>> Detached(Transfer transfer, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots, Bound<Seq<Wire>> wires)
        => Source(transfer).Map(source => Attached(source, slots)).Filter(static attached => !attached.IsEmpty)
            .Map(attached => wires.Write(EditPhase.Commit, Wired.Filter(wire => !attached.Exists(held => held == wire))))
            .ToFin(Fault.Of(UIReason.Unfit, transfer));

    private Seq<Wire> Attached(Socket socket, Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> slots)
        => slots.Exists(slot => slot.Socket == socket && !slot.Output) ? Wired.Filter(wire => wire.To == socket) : [];

    private static Option<Socket> Source(Transfer transfer)
        => transfer switch {
            Transfer.Keys keys => from path in keys.Paths.Head from node in path.Init.Last from port in path.Last select new Socket(node, port),
            Transfer.Files or Transfer.Text or Transfer.Color => None,
        };

    // --- [GEOMETRY]

    private Seq<(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor)> Slots(GraphNode node, SKRect box)
        => from side in Seq((Ports: node.Inputs, Output: false), (Ports: node.Outputs, Output: true))
           from held in side.Ports.Map(static (port, index) => (Port: port, Index: index))
           let at = Flow.Cross.With(Flow.With(Vector2.Zero, side.Output ? 1f : 0f), Flow == PhysicalAxis.Horizontal ? (held.Index + 1.5f) / Rows(node) : (held.Index + 0.5f) / side.Ports.Count)
           select (new Socket(node.Key, held.Port.Key), held.Port, side.Output, at,
               new Vector2(Along(PhysicalAxis.Horizontal, box.Left, box.Right, at.X), Along(PhysicalAxis.Vertical, box.Top, box.Bottom, 1f - at.Y)));

    private int Rows(GraphNode node) => Flow == PhysicalAxis.Horizontal ? 1 + int.Max(node.Inputs.Count, node.Outputs.Count) : 1;

    private Vector2 Size(GraphNode node) => Cell with { Y = Cell.Y * Rows(node) };

    private Option<PlotPlane> Fitted(Seq<SKRect> boxes)
        => from content in NodeFrame.Enclosing(boxes, Cell.Y)
           from ratio in Plane.Proportion.Map(static held => (float)held)
           let width = float.Max(content.Width, content.Height * ratio)
           from across in Centered(Plane, PhysicalAxis.Horizontal, content.MidX, width)
           from plane in Centered(across, PhysicalAxis.Vertical, content.MidY, width / ratio)
           select plane;

    private static Option<PlotPlane> Centered(PlotPlane plane, PhysicalAxis along, float middle, float span)
        => from axis in plane.Dimension(along)
           let half = float.CopySign(span, axis.Domain.Span) / 2f
           from domain in AxisRange.Validated(middle - half, middle + half).ToOption()
           from centered in plane.WithDomain(along, domain)
           select centered;

    private float Along(PhysicalAxis along, float low, float high, float share) => Rising(along) ? float.Lerp(low, high, share) : float.Lerp(high, low, share);

    private float Directed(PhysicalAxis along, float start, float extent) => Rising(along) == (along == PhysicalAxis.Horizontal) ? start : -(start + extent);

    private bool Rising(PhysicalAxis along) => Plane.Dimension(along).Exists(static axis => axis.Domain.Span > 0f);
}
