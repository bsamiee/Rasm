using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    Edits a graph by pointer, by keyboard and with assistive technology. Every edit goes to the snapshot under a name an undo can show, and one it refuses is told where it was tried.
    Arrow keys go from node to node, Command moves one, Space chooses, Delete deletes, and the menu key lists the rest
    """)]
public sealed record NodeGraph(Snapshot<Graph> State, Interaction.Navigate Navigation) : View.Component {
    public GraphLayout Layout { get; init; } = GraphLayout.Default;

    [Description("Solves the layout beside the interface. Without one it is solved as the graph is drawn")]
    public Option<GraphLayoutSession> Session { get; init; }

    [Description("Keys of the nodes, frames, wires and ports a person chose. The last is what a new node goes on and what a port is joined to")]
    public Option<Bound<Selection>> Chosen { get; init; }

    public Option<Bound<Option<PortKey>>> Hovered { get; init; }

    [Description("Draws the inside of a node, in place of its title and the names of its ports")]
    public Func<GraphNode, Option<View>> Body { get; init; } = static _ => None;

    [Description("Colors of port types, in place of those the theme deals out")]
    public HashMap<Key, ColorValue> Colors { get; init; }

    [Description("Nodes a person can add to a graph, under keys it has not used")]
    public Func<Graph, Seq<GraphNode>> Offered { get; init; } = static _ => [];

    [Description("How a node is listed to be added")]
    public Func<GraphNode, Item<GraphNode>> Face { get; init; } = static node => new(node.Title);

    [Description("Whether a person adds, joins and deletes nodes and wires")]
    public bool Rewires { get; init; } = true;

    [Description("Whether a person places nodes and frames them")]
    public bool Arranges { get; init; } = true;

    [Description("Whether nodes and frames have a chevron that collapses them")]
    public bool Collapsible { get; init; } = true;

    [Description("The shape a drag between the nodes draws around them. Without one it moves the view")]
    public Option<Marquee> Marquee { get; init; }

    public bool Snaps { get; init; }
    public bool Minimap { get; init; }

    public override View Build(BuildContext context) {
        Graph graph = State.Targets.Head.IfNone(Graph.Empty);
        PlotPlane unit = (Navigation.Plane.Value || Navigation.Plane.Default).IfNone(PlotPlane.Cartesian.Unit);
        PlacedGraph placed = Session.Match(Some: session => session.Solve(Layout, graph, unit), None: () => context.Remembered(
            (Graph: graph, Layout, Facing: GraphLayout.Facing(unit)), static asked => new PlacedGraph(asked.Graph, asked.Layout, asked.Facing, CancellationToken.None)));
        Option<PlotPlane> whole = unit.Proportion.Bind(ratio => placed.Bounds.Bind(bounds => unit.WithBounds(SKRect.Inflate(bounds, Layout.Cell.Y, Layout.Cell.Y), ratio)))
            || Navigation.Plane.Default;
        PlotPlane plane = (Navigation.Plane.Value || whole).IfNone(unit);
        Interaction.Navigate navigation = Navigation with { Plane = Navigation.Plane with { Value = plane, Default = whole } };
        GraphDrawing drawing = new(this with { Navigation = navigation }, graph, placed, plane, context.Format, plane.Dimension(PhysicalAxis.Horizontal)
            .Map(axis => context.Width * Layout.Cell.X / float.Abs(axis.Domain.Span)).IfNone(float.PositiveInfinity));

        return new Layers(
            new Plotted(plane, new Positioned(plane.Center, drawing.Surface)) {
                Style = StyleRole.Well,
                Behavior = Behavior.None with { Interaction = navigation },
                Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = drawing.Summary },
            }.Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq(new Flex(PhysicalAxis.Horizontal, drawing.Adding(context.Layout.Map(static layout => layout.Query(GraphDrawing.Adder))).ToSeq().Add(navigation.Zooms)) {
                    Align = UnitPoint.TopTrailing,
                }.Stretched(PhysicalAxis.Horizontal), new Layers().Grown())
                + (Minimap ? Seq(new Flex(PhysicalAxis.Horizontal, navigation.Overview(drawing.Outlines)) {
                    Style = StyleRole.Hud,
                    Align = UnitPoint.BottomTrailing,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = drawing.Say("Graph.Overview") },
                }.Stretched(PhysicalAxis.Horizontal)) : [])).Grown()).Grown();
    }
}

internal sealed record GraphDrawing(NodeGraph Editor, Graph Graph, PlacedGraph Placed, PlotPlane Plane, QuantityFormat Format, float CellPixels) {
    private const float HeaderPixels = 18f;
    private const float LabelPixels = 48f;

    private static readonly Key s_edits = new Key.Named("Edits");
    private static readonly Key s_preview = new Key.Named("Preview");
    private static readonly Seq<View> s_gridlines = toSeq(PhysicalAxis.Items).Bind(static along => Seq<View>(
        new View.Mark(new Figure.Grid(along) { Major = false }) { Style = StyleRole.GridFine },
        new View.Mark(new Figure.Grid(along)) { Style = StyleRole.Grid }));
    private static readonly Seq<StyleState> s_signals = [StyleState.Refused, StyleState.Warning, StyleState.Good];
    private static readonly Messages s_messages = Messages.Of(typeof(NodeGraph).Assembly);

    internal static Key Adder { get; } = new Key.Named("Add");

    private HashSet<Key> Chosen { get; } = toHashSet(Selection.Of(Editor.Chosen).Ordered);
    private Option<Key> Lead { get; } = Selection.Of(Editor.Chosen).Lead;
    private Option<(PortKey Port, Option<Key> Wire)> Joinable { get; } = Selection.Of(Editor.Chosen).Lead.Bind(lead =>
        Graph.FindWire(lead).Map(static wire => (Port: wire.From, Wire: Some(wire.Identity))) || Graph.SlotAt(lead).Map(static slot => (Port: slot.Key, Wire: Option<Key>.None)));
    private Seq<Key> ChosenNodes { get; } = Selection.Of(Editor.Chosen).Ordered.Filter(key => Graph.FindNode(key).IsSome).Strict();

    private Option<PortKey> Over => Editor.Hovered.Bind(static hovered => hovered.Value).Bind(identity);

    private bool Folds => Editor.Arranges && Editor.Collapsible;

    private Option<Bound<Selection>> Selecting => Editor.Chosen.Map(chosen => chosen with { Edited = edit => chosen.Edited(edit) >> Revealed(edit) });

    private Option<SKRect> Seen
        => from across in Plane.Dimension(PhysicalAxis.Horizontal)
           from up in Plane.Dimension(PhysicalAxis.Vertical)
           select new SKRect(across.Domain.From, up.Domain.From, across.Domain.To, up.Domain.To).Standardized;

    // --- [SURFACE]

    internal View Surface {
        get {
            Option<SKRect> near = Seen.Map(seen => SKRect.Inflate(seen, float.Max(Editor.Layout.Cell.X, seen.Width * 0.25f), float.Max(Editor.Layout.Cell.Y, seen.Height * 0.25f)));
            HashSet<Key> kept = toHashSet(Lead.ToSeq() + Joinable.ToSeq().Bind(held => held.Port.Node.Cons(held.Wire.Bind(Graph.FindWire).Map(static wire => wire.To.Node).ToSeq())));
            HashSet<Key> visible = near.Map(region => toHashSet(Placed.NodesIn(region))).IfNone(() => toHashSet(Placed.Nodes.Map(static node => node.Value.Key)));
            HashMap<Key, int> cycles = Graph.Schema.Acyclic && !Graph.IsAcyclic
                ? toHashMap(Graph.Topology.Components.Cyclic.Map(static (members, index) => members.Map(member => (member, index))).Flatten()) : [];
            Seq<(Wire Wire, Fin<WireRoute> Route)> wires = near.Map(Placed.WiresIn).IfNone(() => toSeq(Placed.Wires.Keys))
                .Choose(key => from wire in Graph.FindWire(key) from route in Placed.Wires.Find(key) select (Wire: wire, Route: route)).Strict();
            Seq<View> regions = Placed.Frames.Filter(frame => !Graph.Collapsed.Contains(frame.Value.Key)).Choose(frame => Figure.Region.Spanning(frame.Box).Map<View>(region =>
                new View.Mark(region) { Style = new(StyleRole.Group) { States = Chosen.Contains(frame.Value.Key) ? [StyleState.Chosen] : [] } }));
            Seq<Positioned> labels = wires.Choose(static held =>
                from label in held.Wire.Label
                from at in held.Route.ToOption().Bind(static route => route.Middle)
                select new Positioned(at, new View.Text(label) { Role = TypeRole.Note, Style = StyleRole.Tag }) { Align = UnitPoint.Center });
            Interaction.Drag<Graph> drag = new(
                new Bound<Graph>(s_edits, Say("Graph"), Graph, edit => Edited(s_edits, Say(edit.Value.Exists(next =>
                    next.Nodes.Count == Graph.Nodes.Count && next.Frames.Count == Graph.Frames.Count) ? "Graph.Move" : "Graph.Delete"), edit)) {
                    Settable = Editor.Arranges || Editor.Rewires || Editor.Chosen.IsSome,
                },
                new Grips<Graph>(Gripped, (held, targets, _) => Moved(held, targets)) { Removed = Some<Func<Graph, Seq<Key>, Option<GripEdit<Graph>>>>(Removed) }) {
                Chosen = Selecting,
                Walks = true,
                Marquee = Editor.Marquee,
                Snaps = Editor.Snaps,
                Face = (key, _) => (Placed.FindNode(key).Map(node => Faced(node, visible.Contains(key), kept.Contains(key))) || Placed.FindFrame(key).Map(Framed)).IfNone(View.Empty),
                Span = key => (Placed.FindNode(key).Map(static node => node.Box) || Placed.FindFrame(key).Map(Heading)).Map(static box => new Vector2(box.Width, box.Height)),
            };
            return new View.Layers(drag.Drawn(Plane, s_gridlines + regions + wires.Map(held => Wired(held.Wire, held.Route, cycles)) + Seq(new View.Plotted(Plane, labels).Grown())).Grown()
                .Cons(Refusal.ToSeq())) {
                Behavior = Behavior.None with { Drop = Editor.Rewires ? Some(new Drop((transfer, _, _) => Detached(transfer))) : None },
            }.Grown();
        }
    }

    internal string Summary => Format.Listed(Seq(Say("Graph"), Counted("Graph.Nodes", Graph.Nodes.Count), Counted("Graph.Connections", Graph.Wires.Count)));

    internal Seq<View> Outlines => Placed.Nodes.Choose(node => Figure.Region.Spanning(node.Box).Map<View>(region =>
        new View.Mark(region) { Style = new(StyleRole.Card) { States = Chosen.Contains(node.Value.Key) ? [StyleState.Chosen] : [] } }));

    private Option<View> Refusal
        => from latest in Editor.State.Refused.Find(s_edits)
           from at in toSeq(Editor.State.Refused.AsIterable()).Find(row => row.Key != s_edits && row.Value == latest).Map(static row => row.Key) || Lead
           from spot in Placed.FindNode(at).Map(static node => node.Box).Map(static box => new Vector2(box.MidX, box.MidY))
               || Placed.FindFrame(at).Map(Heading).Map(static box => new Vector2(box.MidX, box.MidY))
               || Placed.Wires.Find(at).Bind(static route => route.ToOption()).Bind(static route => route.Middle)
               || Graph.SlotAt(at).Bind(slot => Placed.FindPort(slot.Key)).Map(static port => port.At)
           select new View.Plotted(Plane, new Positioned(spot, Note(Worded(latest)) with { Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Assertive } }) {
               Align = UnitPoint.Bottom,
           }).Grown();

    private static View.Text Note(string text) => new(text) { Role = TypeRole.Note, Style = new(StyleRole.Tag) { States = [StyleState.Refused] } };

    // --- [NODES]

    private View Faced(Placed<GraphNode> held, bool visible, bool kept) {
        GraphNode node = Graph.FindNode(held.Value.Key).IfNone(held.Value);
        bool collapsed = Graph.Collapsed.Contains(node.Key);
        View content = !visible ? View.Empty
            : CellPixels < HeaderPixels || collapsed ? Header(node)
            : new View.Fitted(Editor.Body(node).IfNone(() => CellPixels < LabelPixels ? Header(node) : Listed(node)), Header(node), new View.Layers()) { Along = PhysicalAxis.Vertical };
        return new View.Layers(content.Grown().Cons(kept || (visible && CellPixels >= HeaderPixels) ? Ported(held.Box, held.Ports).ToSeq() : [])) {
            Style = new(StyleRole.Card) { States = node.States },
            Behavior = Behavior.None with { Menu = NodeCommands(node, collapsed) },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = node.Title,
                Expanded = Folds ? Some(!collapsed) : None,
                Value = new AccessValue.Text(Format.Listed(Seq(Counted("Graph.Inputs", node.Inputs.Count), Counted("Graph.Outputs", node.Outputs.Count),
                        Counted("Graph.Connections", Graph.ConnectedTo(node.Key).Count))
                    + Graph.Frames.Find(frame => frame.Nodes.Exists(node.Key.Equals)).Map(frame => Say("Graph.Within", ("frame", frame.Title))).ToSeq())),
            },
        };
    }

    private View.Flex Listed(GraphNode node) {
        int rows = node.Rows(Editor.Layout.Flow);
        BoxSizing row = BoxSizing.Content with { Height = new Sizing.Share(Fraction.Clamped(1f / rows)) };
        (Seq<Port> leading, Seq<Port> trailing) = Editor.Layout.Reverses ? (node.Outputs, node.Inputs) : (node.Inputs, node.Outputs);
        return new(PhysicalAxis.Vertical, Seq<View>(Header(node) with { BoxSizing = row })
            + toSeq(Enumerable.Range(0, rows - 1)).Map(index => (View)new View.Flex(PhysicalAxis.Horizontal,
                Label(leading.At(index), TextAlignment.Left), Label(trailing.At(index), TextAlignment.Right)) { Style = StyleRole.ListRow, BoxSizing = row }));

        static View Label(Option<Port> port, TextAlignment alignment)
            => port.Bind(static held => held.Name).Map<View>(name => new View.Text(name) { MaxLines = 1, Alignment = alignment }).IfNone(View.Empty).Stretched(PhysicalAxis.Horizontal);
    }

    private View.Flex Header(GraphNode node)
        => new(PhysicalAxis.Horizontal, node.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq()
            + Seq(new View.Text(node.Title) { Role = TypeRole.Label, MaxLines = 1, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }.Stretched(PhysicalAxis.Horizontal))
            + (node.States.Contains(StyleState.Busy)
                ? Some<View>(new ProgressIndicator(new Progress.Waiting()) { Track = ValueTrack.Ring })
                : s_signals.Find(node.States.Contains).Map<View>(static signal => new View.Layers { Style = new(StyleRole.Status) { States = [signal] } })).ToSeq()
            + Chevron(node.Key, node.Title).ToSeq()) {
            Style = StyleRole.Header,
        };

    private Seq<Command<Unit>> NodeCommands(GraphNode node, bool collapsed) {
        Seq<Key> nodes = Chosen.Contains(node.Key) ? ChosenNodes : [node.Key];
        string title = Say("Graph.Frame.Title");
        NodeFrame frame = new(Graph.Unused(new Key.Named(title)), title, nodes);
        return [
            .. Editor.Arranges ? Seq(Offer(node.Key, Counted("Graph.Frame", nodes.Count), graph => graph.Framed(frame), frame.Key)) : [],
            .. Folds ? Seq(Folding(node.Key, collapsed, nodes)) : [],
            .. Editor.Arranges && nodes.Exists(Graph.Placed.ContainsKey) ? Seq(Offer(node.Key, Say("Graph.Release"), graph => graph.Released(nodes))) : [],
            .. Editor.Rewires ? Seq(Offer(node.Key, Say("Graph.Delete"), graph => graph.Without(nodes)) with { Emphasis = Emphasis.Destructive }) : [],
        ];
    }

    // --- [FRAMES]

    private SKRect Heading(Placed<NodeFrame> frame)
        => Graph.Collapsed.Contains(frame.Value.Key) ? frame.Box
            : PhysicalAxis.Vertical.Spanned(frame.Box, Plane.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f)
                ? frame.Box.Bottom - Editor.Layout.Cell.Y : frame.Box.Top, Editor.Layout.Cell.Y);

    private View Framed(Placed<NodeFrame> held) {
        NodeFrame frame = Graph.FindFrame(held.Value.Key).IfNone(held.Value);
        bool collapsed = Graph.Collapsed.Contains(frame.Key);
        View title = Editor.Arranges && Lead == Some(frame.Key) ? new TextField(new Bound<string>(frame.Key.Caption(), Say("Graph.Rename"), frame.Title,
                edit => Edited(frame.Key, Say("Graph.Rename"), edit.In<Graph>(graph => graph.FindFrame(frame.Key).Map(static found => found.Title), (graph, text) => graph with {
                    Frames = graph.Frames.Map(found => found.Key == frame.Key ? found with { Title = text } : found).Strict(),
                }))) { Settable = true })
            : new View.Text(frame.Title) { Role = TypeRole.Label, MaxLines = 1 };
        return new View.Layers(new View.Flex(PhysicalAxis.Horizontal, title.Stretched(PhysicalAxis.Horizontal).Cons(Chevron(frame.Key, frame.Title).ToSeq())).Grown()
            .Cons(Ported(held.Box, held.Ports).ToSeq())) {
            Style = collapsed ? StyleRole.Card : StyleRole.Header,
            Behavior = Behavior.None with {
                Menu = [
                    .. Folds ? Seq(Folding(frame.Key, collapsed, frame.Key)) : [],
                    .. Editor.Arranges ? Seq(Offer(frame.Key, Say("Graph.Unframe"), graph => graph.Without(frame.Key))) : [],
                ],
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = frame.Title,
                Expanded = Folds ? Some(!collapsed) : None,
                Value = new AccessValue.Text(Counted("Graph.Nodes", frame.Nodes.Count)),
            },
        };
    }

    private Command<Unit> Folding(Key at, bool collapsed, params Seq<Key> keys) => Offer(at, Say(collapsed ? "Graph.Expand" : "Graph.Collapse"), graph => graph.Folded(!collapsed, keys));

    private Option<View> Chevron(Key owner, string title) {
        bool collapsed = Graph.Collapsed.Contains(owner);
        return !Folds ? None : Some<View>(new View.Layers {
            Key = new Key.Named(nameof(Chevron)).Under(owner),
            Style = new(StyleRole.Chevron) { States = collapsed ? [] : [StyleState.Chosen] },
            Behavior = Behavior.None with {
                Interaction = new Interaction.Press(_ => Committed(owner, Say(collapsed ? "Graph.Expand" : "Graph.Collapse"), graph => graph.Folded(!collapsed, owner))),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Disclosure, Label = title, Expanded = !collapsed },
        });
    }

    // --- [PORTS]

    private Option<View> Ported(SKRect box, Seq<PlacedPort> ports)
        => Plane.WithBounds(box).Filter(_ => !ports.IsEmpty)
            .Map(inside => new View.Plotted(inside, ports.Map(port => new Positioned(port.At, Handle(port)) { Align = UnitPoint.Center })).Grown());

    private View Handle(PlacedPort port) {
        Key key = port.Key.Identity;
        Seq<Wire> attached = Graph.ConnectedTo(port.Key);
        Option<Wire> chosen = attached.Find(wire => Chosen.Contains(wire.Identity));
        Option<Key> carried = (port.Emits ? chosen : chosen || attached.Last).Map(static wire => wire.Identity);
        MessageValue limit = Graph.FindSlot(port.Key).Map(static slot => slot.Room).Filter(static room => room < int.MaxValue)
            .Match<MessageValue>(Some: static room => room, None: static () => "none");
        return new View.Layers(new View.Layers {
            Key = key,
            Style = new(StyleRole.Port) { Series = Series(port.Port.Type), States = Over == Some(port.Key) ? [StyleState.Highlighted] : [] },
            Behavior = Behavior.None with {
                Menu = !Editor.Rewires ? [] : [
                    .. Joinable.Filter(held => held.Port != port.Key && !held.Wire.Exists(id => attached.Exists(wire => wire.Identity == id))).Map(held => Join(port, held))
                        .Map<Command<Unit>>(static join => Row.Run<Unit>(join.Name, _ => join.Run)).ToSeq(),
                    .. attached.Bind(wire => (Editor.Chosen.IsSome ? Seq<Command<Unit>>(Row.Run<Unit>(Say("Graph.Choose", Ends(wire)), _ => Chose(wire.Identity))) : []).Add(Disconnecting(wire))),
                ],
                Drop = !Editor.Rewires ? None : Some(new Drop((transfer, _, _) => Lifted(transfer).Map(lifted => lifted.Port == port.Key ? unitIO : Join(port, lifted).Run))),
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Handle,
                Label = port.Port.Title,
                Value = new AccessValue.Text(Format.Listed(Say("Graph.Port", ("direction", port.Receives && port.Emits ? "other" : port.Emits ? "output" : "input"),
                    ("limit", limit), ("count", attached.Count)).Cons(attached.Map(wire => Named(wire.From == port.Key ? wire.To : wire.From))))),
            },
        }) {
            Behavior = Behavior.None with {
                Interaction = new Interaction.Choose([key], chosen.IsSome ? None : Selecting) {
                    Hovered = Editor.Hovered.Map<Func<Option<Key>, IO<Unit>>>(hovered => over => hovered.Write(EditPhase.Preview, over.Map(_ => port.Key))),
                },
                Lift = !Editor.Rewires ? None : Some(Lift.Of(_ => new DataTransfer.Keys([Seq(port.Key.Node, port.Key.Port) + carried.ToSeq()])) with {
                    Preview = Some<Func<Vector2, View>>(pointer => Preview(port, carried, pointer)),
                }),
            },
        };
    }

    private (string Name, Func<Graph, Fin<Graph>> Change, IO<Unit> Run) Join(PlacedPort to, (PortKey Port, Option<Key> Wire) lifted) {
        Option<Wire> moved = lifted.Wire.Bind(Graph.FindWire).Filter(wire => to.Receives || Chosen.Contains(wire.Identity));
        (PortKey from, PortKey end) = moved.Match(Some: wire => to.Receives ? (wire.From, to.Key) : (to.Key, wire.To), None: () => to.Receives ? (lifted.Port, to.Key) : (to.Key, lifted.Port));
        string name = Say("Graph.Connect", Ends(new Wire(from, end)));
        Func<Graph, Fin<Graph>> change = graph => moved.Match(Some: wire => graph.Rewired(wire.Identity, to.Key), None: () => graph.Connected(lifted.Port, to.Key));
        return (name, change, Committed(to.Key.Identity, name, change));
    }

    private Fin<IO<Unit>> Detached(DataTransfer transfer)
        => Lifted(transfer).Map(lifted => lifted.Wire.Bind(Graph.FindWire).Map(Disconnected).IfNone(unitIO));

    private static Fin<(PortKey Port, Option<Key> Wire)> Lifted(DataTransfer transfer)
        => transfer switch {
            DataTransfer.Keys { Paths: [[var node, var port], ..] } => (new PortKey(node, port), Option<Key>.None),
            DataTransfer.Keys { Paths: [[var node, var port, var wire], ..] } => (new PortKey(node, port), Some(wire)),
            DataTransfer.Keys or DataTransfer.Files or DataTransfer.Text or DataTransfer.Color => Fault.Of(SkiaReason.Unfit, transfer),
        };

    private View Preview(PlacedPort source, Option<Key> carried, Vector2 pointer) {
        (float clearance, float width) = Editor.Layout.WireSize();
        Option<PlacedPort> target = Placed.HitPort(pointer, float.Max(clearance, width)).Filter(key => key != source.Key || Graph.Schema.SelfLoops).Bind(Placed.FindPort);
        Option<Fin<Graph>> joined = target.Map(to => Join(to, (source.Key, carried)).Change(Graph));
        PortKey start = carried.Bind(Graph.FindWire).Map(static wire => wire.From).IfNone(source.Key);
        Wire wire = joined.Bind(static next => next.ToOption()).Bind(static next => next.Wires.Last)
            .IfNone(() => new Wire(start, target.Map(static to => to.Key).IfNone(start))) with { Id = s_preview };
        return new View.Layers(Line(wire, Placed.Route(wire, target.IsSome ? None : Some(pointer)), [joined.Exists(static next => next.IsFail) ? StyleState.Refused : StyleState.Highlighted])
            .Cons(joined.Bind(static next => next.Match<Option<Error>>(Succ: static _ => None, Fail: static error => error)).Map<View>(error => new View.Mark(new Figure.Label(
                new Figure.Path([pointer, pointer + Editor.Layout.Cell with { Y = 0f }]), [Worded(error)])) { Style = new(StyleRole.Tag) { States = [StyleState.Refused] } }).ToSeq()));
    }

    // --- [WIRES]

    private View Wired(Wire wire, Fin<WireRoute> route, HashMap<Key, int> cycles) {
        Key key = wire.Identity;
        bool lit = Chosen.Contains(wire.From.Node) || Chosen.Contains(wire.To.Node)
            || Over.Exists(port => port == wire.From || port == wire.To);
        bool circular = cycles.Find(wire.From.Node).Exists(cycle => cycles.Find(wire.To.Node) == Some(cycle));
        HashSet<StyleState> states = Seq((Holds: Chosen.Contains(key), State: StyleState.Chosen), (Holds: lit, State: StyleState.Highlighted), (Holds: circular, State: StyleState.Warning))
            .Fold(wire.States, static (held, mark) => mark.Holds ? held.TryAdd(mark.State) : held);
        return Line(wire, route, states) with {
            Behavior = Behavior.None with {
                Interaction = Editor.Rewires || Editor.Chosen.IsSome
                    ? Some<Interaction>(new Interaction.Press(_ => Chose(key)) { Delete = Editor.Rewires ? Some(Disconnected(wire)) : None }) : None,
                Menu = Editor.Rewires ? [Disconnecting(wire)] : [],
            },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Link,
                Label = wire.Label.IfNone(() => Say("Graph.Connection", Ends(wire))),
                Value = (wire.Description || route.Match<Option<string>>(Succ: static _ => None, Fail: error => Worded(error))).Map<AccessValue>(static text => new AccessValue.Text(text)),
            },
        };
    }

    private View.Mark Line(Wire wire, Fin<WireRoute> route, HashSet<StyleState> states)
        => new(new Figure.Path(route.Map(static held => held.Polyline()).IfFail(Seq<Vector2>()))) {
            Key = wire.Identity,
            Style = new(StyleRole.Wire) {
                Series = (Graph.FindPort(wire.From) || Graph.FindPort(wire.To)).Map(port => Series(port.Type)),
                States = route.IsFail ? states.TryAdd(StyleState.Refused) : states,
            },
        };

    private DataSeries Series(Key type) => new(Graph.TypeOrdinal(type)) { Color = Editor.Colors.Find(type) };

    private IO<Unit> Disconnected(Wire wire) => Committed(wire.Identity, Say("Graph.Disconnect", Ends(wire)), graph => graph.Without(wire.Identity));

    private Command<Unit> Disconnecting(Wire wire) => Row.Run<Unit>(Say("Graph.Disconnect", Ends(wire)), _ => Disconnected(wire));

    // --- [ADDING]

    internal Option<View> Adding(Option<Bound<string>> query) {
        Seq<GraphNode> offered = Editor.Rewires ? Editor.Offered(Graph) : [];
        return offered.IsEmpty ? None : Some<View>(new View.Opening(new View.Layers(new View.Layers { Style = StyleRole.Add }), () => new Menu<Graph>(
            toSeq(offered.Map(node => (Node: node, Item: Editor.Face(node))).Filter(static row => !row.Item.Omitted).AsEnumerable().GroupBy(static row => row.Item.Section)).Bind(section => {
                Seq<Row<Graph>> rows = toSeq(section).Map<Row<Graph>>(row => Row.Run<Graph>(row.Item.Name, graph => graph.Added(row.Node, Lead).Map(_ =>
                    Committed(Lead.IfNone(Adder), Say("Graph.Added", ("node", row.Node.Title)), held => held.Added(row.Node, Lead)) >> Chose(row.Node.Key))) with {
                    Key = row.Node.Key,
                    Help = row.Item.Note,
                    Terms = row.Item.Terms,
                    Appearance = row.Item.Appearance,
                }).Strict();
                return section.Key.Match(Some: title => Seq<Row<Graph>>(new Group<Graph>(rows) { Name = title }), None: () => rows);
            }), Editor.State) { Query = query }) {
            Key = Adder,
            Style = new(StyleRole.Button) { States = [StyleState.Borderless] },
            Behavior = Behavior.None with { Help = new View.Text(Say("Graph.Add")) { Role = TypeRole.Note } },
            Spoken = Accessible.Derived with { Role = AccessRole.MenuButton, Label = Say("Graph.Add"), Shortcut = new Shortcut.Pressed('a') { Modifiers = KeyModifiers.Shift } },
        });
    }

    // --- [ARRANGING]

    private Seq<Grip> Gripped(Graph graph)
        => Placed.Frames.Map(frame => new Grip(frame.Value.Key, Heading(frame).Location))
            + Placed.Nodes.Map(node => new Grip(node.Value.Key, graph.Placed.Find(node.Value.Key).Filter(Figure.Placeable).IfNone((Vector2)node.Box.Location)));

    private Graph Moved(Graph graph, Seq<Grip> targets) {
        return !Editor.Arranges ? graph : targets.Fold(graph, (held, target) => Placed.FindFrame(target.Key).Match(
            Some: frame => Shifted(held, frame.Value, target.At - (Vector2)Heading(frame).Location),
            None: () => held with { Placed = held.Placed.AddOrUpdate(target.Key, target.At) }));

        Graph Shifted(Graph held, NodeFrame frame, Vector2 by)
            => held with {
                Placed = held.Placed.AddOrUpdateRange(frame.Nodes.Choose(node => (graph.Placed.Find(node) || Placed.Positions.Find(node)).Map(at => (node, at + by)))),
                Frames = held.Frames.Map(found => found.Key == frame.Key ? found with {
                    Bounds = found.Bounds.Map(box => new SKRect(box.Left + by.X, box.Top + by.Y, box.Right + by.X, box.Bottom + by.Y)),
                } : found).Strict(),
            };
    }

    private Option<GripEdit<Graph>> Removed(Graph graph, Seq<Key> keys) {
        Seq<Key> gone = (keys + toSeq(Chosen).Filter(key => graph.FindWire(key).IsSome)).Distinct()
            .Filter(key => graph.FindFrame(key).IsSome ? Editor.Arranges : Editor.Rewires).Strict();
        return gone.IsEmpty ? None : Some(new GripEdit<Graph>(graph.Without(gone), toHashMap(gone.Map(static key => (key, Option<Key>.None)))));
    }

    private IO<Unit> Revealed(Edit<Selection> edit)
        => (from chosen in Editor.Chosen.Filter(_ => edit.Phase == EditPhase.Commit && Editor.Navigation.Plane.Settable)
            from lead in edit.From(chosen.Value).ToOption().Bind(static next => next.Lead)
            from box in Placed.FindNode(lead).Map(static node => node.Box) || Placed.FindFrame(lead).Map(Heading)
            from seen in Seen.Filter(seen => !seen.IntersectsWith(box))
            from plane in Plane.Shifted(new Vector2(box.MidX - seen.MidX, box.MidY - seen.MidY))
            select Editor.Navigation.Plane.Write(EditPhase.Commit, plane)).IfNone(unitIO);

    // --- [EDITS]

    private IO<Unit> Edited(Key at, string name, Edit<Graph> edit)
        => Editor.State.Edited(new Property<Graph, Unit>(at, name, static _ => None), edit with { Fields = [s_edits] });

    private IO<Unit> Committed(Key at, string name, Func<Graph, Fin<Graph>> change) => Edited(at, name, new Edit<Graph>(EditPhase.Commit, change));

    private IO<Unit> Chose(Key key)
        => Selecting.Map(chosen => chosen.Write(EditPhase.Commit, Selection.Of(Editor.Chosen).Changed(SelectionChange.Replace, key))).IfNone(unitIO);

    private Command<Unit> Offer(Key at, string name, Func<Graph, Fin<Graph>> change, Option<Key> chosen = default)
        => Row.Run<Unit>(name, _ => chosen.Fold(Committed(at, name, change), (run, key) => run >> Chose(key)));

    // --- [WORDS]

    internal string Say(string message, params Seq<(string Name, MessageValue Value)> arguments) => s_messages.Write(Format.Culture, message, arguments);

    private string Counted(string message, int count) => Say(message, ("count", count));

    private string Named(PortKey port)
        => Format.Listed(Graph.FindSlot(port).Map(static slot => Seq(slot.Node.Title, slot.Port.Title)).IfNone(() => Seq(port.Node.Identifier, port.Port.Identifier)));

    private Seq<(string Name, MessageValue Value)> Ends(Wire wire) => [("from", Named(wire.From)), ("to", Named(wire.To))];

    private string Worded(Error error)
        => error is Fault<GraphReason> { Subject: string subject } fault
            ? fault.Reason.Map(reason => Say("Graph.Refused", ("reason", reason.Key), ("port", subject))).IfNone(error.Message) : error.Message;
}
