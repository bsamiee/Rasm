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

public sealed record NodeGraph(Snapshot<Graph> State, Interaction.Navigate Navigation) : View.Component {
    public GraphLayout Layout { get; init; } = new();
    public Option<GraphLayoutSession> Session { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Bound<Option<PortKey>>> Hovered { get; init; }

    public Func<GraphNode, Option<View>> Body { get; init; } = static _ => None;
    public HashMap<Key, ColorValue> Colors { get; init; }
    public Func<GraphNode, Seq<Port>> Inputs { get; init; } = static _ => [];
    public Option<Func<Seq<Key>, IO<DataTransfer>>> Copied { get; init; }
    public Option<Func<DataTransfer, Option<Key>, Fin<IO<Unit>>>> Pasted { get; init; }
    public Func<Graph, Seq<GraphNode>> Offered { get; init; } = static _ => [];
    public Func<GraphNode, Item<GraphNode>> Face { get; init; } = static node => new(node.Title);

    public bool Rewires { get; init; } = true;
    public bool Arranges { get; init; } = true;
    public bool Collapsible { get; init; } = true;
    public Option<Marquee> Marquee { get; init; }
    public Func<float, bool> Minimap { get; init; } = static _ => false;
    public Fraction Overscan { get; init; } = Fraction.Clamped(0.25f);
    public BoxSizing ConnectionMenu { get; init; } = new(new Sizing.Fixed(new StyleLength { Controls = 9f }), Sizing.Content with { Max = new StyleLength { Controls = 12f } });

    public override View Build(BuildContext context) {
        Graph graph = State.Targets.Head.IfNone(Graph.Empty);
        Option<PlotPlane> canvas = from natural in Navigation.Natural
                                   let height = Height is Sizing.Fixed fixedHeight ? context.Theme.Points(fixedHeight.Extent) : context.Height
                                   from sized in PlotPlane.Cartesian.FromBounds(SKRect.Create(float.Max(1f, context.Width) * natural.X, height * natural.Y), PhysicalAxis.Vertical).ToOption()
                                   select (PlotPlane)sized;
        Option<PlotPlane> seen = Navigation.Plane.Value.Bind(current =>
            (from ratio in canvas.Bind(static area => area.Proportion)
             from vertical in current.Dimension(PhysicalAxis.Vertical)
             let extent = float.Abs(vertical.Domain.Span) * new Vector2((float)ratio, 1f)
             from resized in current.WithBounds(SKRect.Create(current.Center - extent / 2f, new SKSize(extent)))
             select resized) || Some(current));
        PlotPlane unit = (seen || Navigation.Plane.Default || canvas).IfNone(PlotPlane.Cartesian.Unit);
        (PlacedGraph placed, Option<(Error Reason, IO<Unit> Retry)> failure) = Session.Map(session => session.Solve(Layout, graph, unit))
            .IfNone(() => (context.Remembered((Graph: graph, Layout, Facing: GraphLayout.Facing(unit)),
                static asked => new PlacedGraph(asked.Graph, asked.Layout, asked.Facing, None, CancellationToken.None)), None));
        Option<PlotPlane> whole = unit.Proportion.Bind(ratio => placed.Bounds.Bind(bounds => unit.WithBounds(SKRect.Inflate(bounds, Layout.Cell.Y, Layout.Cell.Y), ratio)))
            || Navigation.Plane.Default || canvas;
        PlotPlane plane = (seen || whole).IfNone(unit);
        Interaction.Navigate navigation = Navigation with { Plane = Navigation.Plane with { Value = plane, Default = whole } };
        GraphDrawing drawing = new(this with { Navigation = navigation }, placed, plane, context.Format, Selection.Of(Chosen),
            plane.Dimension(PhysicalAxis.Horizontal).Map(axis => context.Width / float.Abs(axis.Domain.Span) / context.Theme.Control).IfNone(float.PositiveInfinity));
        Option<View> retry = failure.Map<View>(held => Buttons.Pressable([new Text(held.Reason.Message) { Role = TypeRole.Note }], Some<Interaction>(new Interaction.Press(_ => held.Retry)),
            new() { Label = held.Reason.Message, Refused = held.Reason }, [StyleState.Refused]));

        return new Layers(
            new Plotted(plane, new Positioned(plane.Center, drawing.Surface)) {
                Style = StyleRole.Well,
                Behavior = Behavior.None with { Interaction = navigation },
                Accessibility = new() { Role = AccessibilityRole.Group, Label = drawing.Summary },
            }.Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq(new Flex(PhysicalAxis.Horizontal, retry.ToSeq() + drawing.Adding(context.Layout).ToSeq().Add(navigation.Zooms)) { Align = UnitPoint.TopTrailing }.Stretched(PhysicalAxis.Horizontal))
                + drawing.Joining(context.Layout).ToSeq()
                + Seq(new Layers().Grown())
                + (Minimap(context.Width) ? Seq(new Flex(PhysicalAxis.Horizontal, navigation.Overview(drawing.Outlines)) {
                    Style = StyleRole.Hud,
                    Align = UnitPoint.BottomTrailing,
                    Accessibility = new() { Role = AccessibilityRole.Group, Label = drawing.Say("Graph.Overview") },
                }.Stretched(PhysicalAxis.Horizontal)) : [])).Grown()).Grown();
    }
}

internal sealed record GraphDrawing(NodeGraph Editor, PlacedGraph Placed, PlotPlane Plane, QuantityFormat Format, Selection Selected, float ControlsPerUnit) {
    private Graph Graph { get; } = Placed.Graph;
    private static readonly Key s_edits = new Key.Slot(nameof(NodeGraph));
    private static readonly Key s_preview = new Key.Named("Preview");
    private static readonly Key s_reason = new Key.Slot(nameof(GraphReason));
    private static readonly Key s_inputs = new Key.Named("Inputs");

    private static readonly Seq<View> s_gridlines = toSeq(PhysicalAxis.Items).Bind(static along => Seq<View>(
        new View.Mark(new Figure.Grid(along) { Major = false }) { Style = StyleRole.GridFine },
        new View.Mark(new Figure.Grid(along)) { Style = StyleRole.Grid }));

    private static readonly Seq<StyleState> s_signals = [StyleState.Refused, StyleState.Warning, StyleState.Good];
    private static readonly Messages s_messages = Messages.Of(typeof(NodeGraph).Assembly);

    private static Key Adder { get; } = new Key.Named("Add");

    private HashSet<Key> Chosen { get; } = toHashSet(Selected.Ordered);
    private HashMap<Key, string> Frames { get; } = toHashMap(Placed.Graph.Frames.Bind(static frame => frame.Nodes.Map(key => (key, frame.Title))));

    private Option<(PortKey Port, Option<Key> Wire)> Joinable { get; } = Selected.Ordered.Rev().Choose(key =>
        Placed.Graph.FindWire(key).Map(static wire => (Port: wire.From, Wire: Some(wire.Identity))) || Placed.Graph.SlotAt(key).Map(static slot => (Port: slot.Key, Wire: Option<Key>.None))).Head;

    private Seq<Key> ChosenNodes { get; } = Selected.Ordered.Filter(key => Placed.Graph.FindNode(key).IsSome).Strict();

    internal View Surface {
        get {
            Option<SKRect> near = Seen.Map(seen => SKRect.Inflate(seen, float.Max(Editor.Layout.Cell.X, seen.Width * (float)Editor.Overscan), float.Max(Editor.Layout.Cell.Y, seen.Height * (float)Editor.Overscan)));
            HashSet<Key> kept = toHashSet(Selected.Lead.ToSeq() + Joinable.ToSeq().Bind(held => held.Port.Node.Cons(held.Wire.Bind(Graph.FindWire).Map(static wire => wire.To.Node).ToSeq())));
            HashSet<Key> visible = near.Map(region => toHashSet(Placed.NodesIn(region))).IfNone(() => toHashSet(Placed.Nodes.Map(static node => node.Value.Key)));
            HashMap<Key, int> cycles = Graph.Schema.Acyclic && !Graph.IsAcyclic
                ? toHashMap(Graph.Topology.Components(CancellationToken.None).Cyclic.Map(static (members, index) => members.Map(member => (member, index))).Flatten()) : [];
            Seq<(Wire Wire, Fin<WireRoute> Route)> wires = near.Map(Placed.WiresIn).IfNone(() => toSeq(Placed.Wires.Keys))
                .Choose(key => from wire in Graph.FindWire(key) from route in Placed.Wires.Find(key) select (Wire: wire, Route: route)).Strict();
            Seq<View> regions = Placed.Frames.Filter(frame => !Graph.Collapsed.Contains(frame.Value.Key)).Choose(frame => Outline(frame.Value.Key, frame.Box, StyleRole.Group));
            Seq<Positioned> labels = wires.Choose(static held =>
                from label in held.Wire.Label
                from route in held.Route.ToOption()
                select new Positioned(route.Middle, new View.Text(label) { Role = TypeRole.Note, Style = StyleRole.Tag }) { Align = UnitPoint.Center });
            Interaction.Drag<Graph> drag = new(
                new Bound<Graph>(s_edits, Say("Graph"), Graph, edit => Edited(Selected.Lead.IfNone(s_edits), Say(edit.Value.Exists(next =>
                    next.Nodes.Count == Graph.Nodes.Count && next.Frames.Count == Graph.Frames.Count) ? "Graph.Move" : "Graph.Delete"), edit)) {
                    Settable = Editor.Arranges || Editor.Rewires || Editor.Chosen.IsSome,
                },
                new Grips<Graph>(Gripped, (held, targets, _) => Moved(held, targets)) { Removed = Some(Removed) }) {
                Chosen = Selecting,
                Walks = true,
                Marquee = Editor.Marquee,
                Face = (key, _) => (Placed.FindNode(key).Map<View>(node => Faced(node, visible.Contains(key), kept.Contains(key))) || Placed.FindFrame(key).Map(Framed)).IfNone(View.Empty),
                Span = key => BoxOf(key).Map(static box => new Vector2(box.Width, box.Height)),
            };
            Seq<Positioned> notes = toSeq(Editor.State.Refused.AsIterable()).Choose(entry =>
                (BoxOf(entry.Key).Map(static box => new Vector2(box.MidX, box.MidY))
                    || Placed.Wires.Find(entry.Key).Bind(static route => route.ToOption()).Map(static route => route.Middle)
                    || Graph.SlotAt(entry.Key).Bind(slot => Placed.FindPort(slot.Key)).Map(static port => port.At))
                .Map(spot => new Positioned(spot, new View.Text(Worded(entry.Value)) {
                    Key = s_reason.Under(entry.Key),
                    Role = TypeRole.Note,
                    Style = new(StyleRole.Tag) { States = [StyleState.Refused] },
                }) { Align = UnitPoint.Bottom }));
            return new View.Layers(drag.Drawn(Plane, s_gridlines + regions + wires.Map(held => Wired(held.Wire, held.Route, cycles)) + Seq(new View.Plotted(Plane, labels).Grown())).Grown()
                .Cons(notes.IsEmpty ? [] : Seq(new View.Plotted(Plane, notes).Grown()))) {
                Behavior = Behavior.None with {
                    Drop = Editor.Rewires ? Some(new Drop((transfer, _, _) => transfer switch {
                        CarriedItems items => Lifted(items).Map(lifted => lifted.Wire.Bind(Graph.FindWire).Filter(Graph.IsLoose).Map(Disconnected).IfNone(unitIO)),
                        _ => Editor.Pasted.ToFin(Fault.Of(SkiaReason.Unfit, transfer)).Bind(paste => paste(transfer, Selected.Lead)),
                    })) : None,
                    Lift = Editor.Copied.Map(copy => new Lift(keys => copy(ChosenNodes.IsEmpty ? keys.Filter(key => Graph.FindNode(key).IsSome).Strict() : ChosenNodes))),
                },
            }.Grown();
        }
    }

    internal string Summary => Format.Listed(Seq(Say("Graph"), Counted("Graph.Nodes", Graph.Nodes.Count), Counted("Graph.Connections", Graph.Wires.Count)));
    internal Seq<View> Outlines => Placed.Nodes.Choose(node => Outline(node.Value.Key, node.Box, StyleRole.Card));

    private Option<PortKey> Over => Editor.Hovered.Bind(static hovered => hovered.Value).Bind(identity);
    private Option<Bound<Selection>> Selecting => Editor.Chosen.Map(chosen => chosen with { Edited = edit => chosen.Edited(edit) >> Revealed(edit) });

    private Option<SKRect> Seen
        => from across in Plane.Dimension(PhysicalAxis.Horizontal)
           from up in Plane.Dimension(PhysicalAxis.Vertical)
           select new SKRect(across.Domain.From, up.Domain.From, across.Domain.To, up.Domain.To).Standardized;

    private Option<SKRect> BoxOf(Key key) => Placed.FindNode(key).Map(static node => node.Box) || Placed.FindFrame(key).Map(Heading);

    private SKRect Heading(PlacedBox<NodeFrame> frame)
        => Graph.Collapsed.Contains(frame.Value.Key) ? frame.Box
            : PhysicalAxis.Vertical.Spanned(frame.Box, Plane.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f)
                ? frame.Box.Bottom - Editor.Layout.Cell.Y : frame.Box.Top, Editor.Layout.Cell.Y);

    private AccessibilityProperties Told(Key key)
        => Editor.State.Refused.Find(key).Map(reason => new AccessibilityProperties {
            Refused = Error.New(reason.Code, Worded(reason), reason), ErrorMessage = s_reason.Under(key),
        }).IfNone(AccessibilityProperties.Empty);

    private Option<View> Outline(Key key, SKRect box, StyleRole role)
        => Figure.Region.Spanning(box).Map<View>(region => new View.Mark(region) { Style = new(role) { States = Chosen.Contains(key) ? [StyleState.Chosen] : [] } });

    private Command<Unit> Folding(Key at, bool collapsed, params Seq<Key> keys) => Offer(at, Say(collapsed ? "Graph.Expand" : "Graph.Collapse"), graph => graph.Folded(!collapsed, keys));

    private Option<View> Chevron(Key owner, string title, bool collapsed)
        => Editor.Collapsible ? Some(Buttons.Disclosure(!collapsed,
            Committed(owner, Say(collapsed ? "Graph.Expand" : "Graph.Collapse"), graph => graph.Folded(!collapsed, owner)), owner, title)) : None;

    private static Fin<(PortKey Port, Option<Key> Wire)> Lifted(CarriedItems items)
        => items.Paths switch {
            [[var node, var port], ..] => (new PortKey(node, port), Option<Key>.None),
            [[var node, var port, var wire], ..] => (new PortKey(node, port), Some(wire)),
            _ => Fault.Of(SkiaReason.Unfit, (DataTransfer)items),
        };

    // --- [NODES]

    private View.Layers Faced(PlacedBox<GraphNode> held, bool visible, bool kept) {
        GraphNode node = held.Value;
        bool collapsed = Graph.Collapsed.Contains(node.Key);
        float across = held.Box.Width * ControlsPerUnit;
        bool interactive = visible && across >= 1f;
        View header = visible ? Header(node, collapsed) : View.Empty;
        View content = !interactive || collapsed ? header : new View.Fitted(Editor.Body(node).IfNone(() =>
            across < 2f && !node.Inputs.IsEmpty && !node.Outputs.IsEmpty ? header : Listed(node, header)), header, new View.Layers()) { Along = PhysicalAxis.Vertical };
        return new View.Layers(content.Grown().Cons(kept || interactive ? Ported(held.Box, held.Ports).ToSeq() : [])) {
            Style = new(StyleRole.Card) { States = node.States },
            Behavior = Behavior.None with {
                Menu = NodeCommands(node, collapsed),
                Drop = Editor.Rewires ? Some(Drop.Of<CarriedItems>((items, _, _) => Lifted(items).Bind<IO<Unit>>(lifted => (Fitting(node, lifted), Selecting.IsSome) switch {
                    ([], _) => Fault.Of(GraphReason.Mismatch, node.Title),
                    ([_, _, ..], true) => Chose(lifted.Wire.IfNone(lifted.Port.Identity), node.Key),
                    ([var (port, receives), ..], _) => Join(node.Key, port, receives, lifted).Run,
                }))) : None,
            },
            Accessibility = Told(node.Key) with {
                Role = AccessibilityRole.Group,
                Label = node.Title,
                Expanded = Editor.Collapsible ? Some(!collapsed) : None,
                Value = Format.Listed(Seq(Counted("Graph.Inputs", node.Inputs.Count), Counted("Graph.Outputs", node.Outputs.Count),
                        Counted("Graph.Connections", Graph.ConnectedTo(node.Key).Count))
                    + Frames.Find(node.Key).Map(frame => Say("Graph.Within", ("frame", frame))).ToSeq()),
            },
        };
    }

    private View.Flex Listed(GraphNode node, View header) {
        int rows = node.Rows(Editor.Layout.Flow);
        BoxSizing row = BoxSizing.Content with { Height = new Sizing.Share(Fraction.Clamped(1f / rows)) };
        (Seq<Port> leading, Seq<Port> trailing) = Editor.Layout.Reverses ? (node.Outputs, node.Inputs) : (node.Inputs, node.Outputs);
        return new(PhysicalAxis.Vertical, Seq(header with { BoxSizing = row })
            + toSeq(Enumerable.Range(0, rows - 1)).Map(index => (View)new View.Flex(PhysicalAxis.Horizontal,
                Label(leading.At(index), TextAlignment.Left), Label(trailing.At(index), TextAlignment.Right)) { Style = StyleRole.ListRow, BoxSizing = row }));

        static View Label(Option<Port> port, TextAlignment alignment)
            => port.Bind(static held => held.Name).Map<View>(name => new View.Text(name) { MaxLines = 1, Alignment = alignment }).IfNone(View.Empty).Stretched(PhysicalAxis.Horizontal);
    }

    private View.Flex Header(GraphNode node, bool collapsed)
        => new(PhysicalAxis.Horizontal, node.Icon.Map<View>(static icon => new View.Glyph(icon)).ToSeq()
            + Seq(new View.Text(node.Title) { Role = TypeRole.Label, MaxLines = 1, Accessibility = new() { Role = AccessibilityRole.Heading } }.Stretched(PhysicalAxis.Horizontal))
            + (node.States.Contains(StyleState.Busy)
                ? Some<View>(new ProgressIndicator(new Progress.Waiting()) { Track = ValueTrack.Ring })
                : s_signals.Find(node.States.Contains).Map<View>(static signal => new View.Layers { Style = new(StyleRole.Status) { States = [signal] } })).ToSeq()
            + Chevron(node.Key, node.Title, collapsed).ToSeq()) {
            Style = StyleRole.Header,
        };

    private Seq<Command<Unit>> NodeCommands(GraphNode node, bool collapsed) {
        Seq<Key> nodes = Chosen.Contains(node.Key) ? ChosenNodes : [node.Key];
        return [
            .. Editor.Arranges ? Seq<Command<Unit>>(Row.Run<Unit>(Counted("Graph.Frame", nodes.Count), _ => {
                string title = Say("Graph.Frame.Title");
                NodeFrame frame = new(Graph.Unused(new Key.Named(title)), title, nodes);
                return Committed(node.Key, Counted("Graph.Frame", nodes.Count), graph => graph.Framed(frame)) >> Chose(frame.Key);
            })) : [],
            .. Editor.Collapsible ? Seq(Folding(node.Key, collapsed, nodes)) : [],
            .. Editor.Arranges && nodes.Exists(Graph.Placed.ContainsKey) ? Seq(Offer(node.Key, Say("Graph.Release"), graph => graph.Released(nodes))) : [],
            .. Editor.Rewires ? Seq(Offer(node.Key, Say("Graph.Delete"), graph => graph.Without(nodes)) with { Emphasis = Emphasis.Destructive }) : [],
        ];
    }

    // --- [FRAMES]

    private View Framed(PlacedBox<NodeFrame> held) {
        NodeFrame frame = held.Value;
        bool collapsed = Graph.Collapsed.Contains(frame.Key);
        bool editing = Editor.Chosen.IsNone || Selected.Lead == Some(frame.Key) || Editor.State.Held == Some(frame.Key);
        View title = Editor.Arranges && editing ? new TextField(new Bound<string>(frame.Key.Caption(), Say("Graph.Rename"), frame.Title,
                edit => Edited(frame.Key, Say("Graph.Rename"), edit.In<Graph>(graph => graph.FindFrame(frame.Key).Map(static found => found.Title), (graph, text) => graph with {
                    Frames = graph.Frames.Map(found => found.Key == frame.Key ? found with { Title = text } : found).Strict(),
                }))) { Settable = true })
            : new View.Text(frame.Title) { Role = TypeRole.Label, MaxLines = 1 };
        return new View.Layers(new View.Flex(PhysicalAxis.Horizontal, title.Stretched(PhysicalAxis.Horizontal).Cons(Chevron(frame.Key, frame.Title, collapsed).ToSeq())).Grown()
            .Cons(Ported(held.Box, held.Ports).ToSeq())) {
            Style = collapsed ? StyleRole.Card : StyleRole.Header,
            Behavior = Behavior.None with {
                Menu = [
                    .. Editor.Collapsible ? Seq(Folding(frame.Key, collapsed, frame.Key)) : [],
                    .. Editor.Arranges ? Seq(Offer(frame.Key, Say("Graph.Unframe"), graph => graph.Without(frame.Key))) : [],
                ],
            },
            Accessibility = Told(frame.Key) with {
                Role = AccessibilityRole.Group,
                Label = frame.Title,
                Expanded = Editor.Collapsible ? Some(!collapsed) : None,
                Value = Counted("Graph.Nodes", frame.Nodes.Count),
            },
        };
    }

    // --- [PORTS]

    private Option<View> Ported(SKRect box, Seq<PlacedPort> ports)
        => Plane.WithBounds(box).Filter(_ => !ports.IsEmpty)
            .Map(inside => new View.Plotted(inside, ports.Map(port => new Positioned(port.At, Handle(port)) { Align = UnitPoint.Center })).Grown());

    private View.Layers Handle(PlacedPort port) {
        Key key = port.Key.Identity;
        Seq<Wire> attached = Graph.ConnectedTo(port.Key);
        Option<Wire> chosen = attached.Find(wire => Chosen.Contains(wire.Identity));
        Option<Key> carried = (port.Emits ? chosen : chosen || attached.Last).Map(static wire => wire.Identity);
        MessageValue limit = Graph.FindSlot(port.Key).Map(static slot => slot.Room).Filter(static room => room < int.MaxValue)
            .Match<MessageValue>(Some: static room => room, None: static () => "none");
        return new View.Layers {
            Key = key,
            Style = new(StyleRole.Port) { Series = Series(port.Port.Type), States = Over == Some(port.Key) ? [StyleState.Highlighted] : [] },
            Behavior = Behavior.None with {
                Interaction = new Interaction.Choose([key], chosen.IsSome ? None : Selecting) {
                    Hovered = Editor.Hovered.Map<Func<Option<Key>, IO<Unit>>>(hovered => over => hovered.Write(EditPhase.Preview, over.Map(_ => port.Key))),
                },
                Lift = !Editor.Rewires ? None : Some(Lift.Of(_ => new CarriedItems([Seq(port.Key.Node, port.Key.Port) + carried.ToSeq()])) with {
                    Preview = Some<Func<Vector2, View>>(pointer => Preview(port, carried, pointer)),
                }),
                Menu = !Editor.Rewires ? [] : [
                    .. Joinable.Filter(held => held.Port != port.Key && !held.Wire.Exists(id => attached.Exists(wire => wire.Identity == id))).Map(held => Join(port.Key.Node, port.Port, port.Receives, held))
                        .Map<Command<Unit>>(static join => Row.Run<Unit>(join.Name, _ => join.Run)).ToSeq(),
                    .. attached.Bind(wire => (Editor.Chosen.IsSome ? Seq<Command<Unit>>(Row.Run<Unit>(Say("Graph.Choose", Ends(wire)), _ => Chose(wire.Identity))) : []) + Disconnecting(wire).ToSeq()),
                ],
                Drop = !Editor.Rewires ? None : Some(Drop.Of<CarriedItems>((items, _, _) => Lifted(items).Map(lifted =>
                    lifted.Port == port.Key && !Graph.Schema.SelfLoops ? unitIO : Join(port.Key.Node, port.Port, port.Receives, lifted).Run))),
            },
            Accessibility = Told(key) with {
                Role = AccessibilityRole.Handle,
                Label = port.Port.Title,
                Value = Format.Listed(Say("Graph.Port", ("direction", port.Receives && port.Emits ? "other" : port.Emits ? "output" : "input"),
                    ("limit", limit), ("count", attached.Count)).Cons(attached.Map(wire => Named(wire.From == port.Key ? wire.To : wire.From)))),
            },
        };
    }

    private (string Name, IO<Unit> Run) Join(Key node, Port port, bool receives, (PortKey Port, Option<Key> Wire) lifted) {
        PortKey to = new(node, port.Key);
        (Wire link, Option<Wire> replacing) = Link(to, receives, lifted);
        bool added = receives && Graph.FindPort(to).IsNone;
        string name = Say("Graph.Connect", ("from", Label(link.From)), ("to", Label(link.To)));
        return (name, Committed(added ? node : to.Identity, name, graph => {
            Graph open = receives ? graph.With(node, port) : graph;
            return replacing.Match(Some: prior => open.Rewired(prior.Identity, to), None: () => open.Connected(lifted.Port, to));
        }));

        string Label(PortKey key) => added && key == to ? Format.Listed(Seq(Graph.FindNode(node).Map(static held => held.Title).IfNone(node.Identifier), port.Title)) : Named(key);
    }

    private (Wire Wire, Option<Wire> Replacing) Link(PortKey to, bool receives, (PortKey Port, Option<Key> Wire) lifted)
        => lifted.Wire.Filter(key => receives || Chosen.Contains(key)).Bind(Graph.FindWire).Match(
            Some: wire => (receives ? wire with { To = to } : wire with { From = to }, Some(wire)),
            None: () => (Graph.Directed(lifted.Port, to, receives), Option<Wire>.None));

    private View.Layers Preview(PlacedPort source, Option<Key> carried, Vector2 pointer) {
        Option<Wire> previous = carried.Bind(Graph.FindWire);
        (float clearance, float width) = Editor.Layout.WireSize(previous);
        Option<PlacedPort> target = Placed.HitPort(pointer, float.Max(clearance, width)).Filter(key => key != source.Key || Graph.Schema.SelfLoops).Bind(Placed.FindPort);
        Option<Fin<Graph>> joined = target.Map(to => Link(to.Key, to.Receives, (source.Key, carried))).Map(link => Graph.Connected(link.Wire, link.Replacing.Map(static prior => prior.Identity)));
        PortKey start = previous.Map(static wire => wire.From).IfNone(source.Key);
        Wire wire = joined.Bind(static next => next.ToOption()).Bind(static next => next.Wires.Last)
            .IfNone(() => new Wire(start, target.Map(static to => to.Key).IfNone(start))) with { Id = s_preview };
        return new View.Layers(Line(wire, Placed.Route(wire, target.IsSome ? None : Some(pointer), CancellationToken.None), [joined.Exists(static next => next.IsFail) ? StyleState.Refused : StyleState.Highlighted])
            .Cons(joined.Bind(static next => next.Match<Option<Error>>(Succ: static _ => None, Fail: static error => error)).Map<View>(error => new View.Mark(new Figure.Label(
                new Figure.Path([pointer, pointer + Editor.Layout.Cell with { Y = 0f }]), [Worded(error)])) { Style = new(StyleRole.Tag) { States = [StyleState.Refused] } }).ToSeq()));
    }

    // --- [MENUS]

    internal Option<View> Joining(Option<Bound<SessionLayout>> layout)
        => from lifted in Joinable.Filter(_ => Editor.Rewires)
           from node in Selected.Lead.Bind(Graph.FindNode)
           let fitting = Fitting(node, lifted)
           where !fitting.IsEmpty
           let query = layout.Map(static held => held.Query(s_inputs))
           select (View)new Menu<Graph>(Sectioned(fitting.Map(held => {
               (string name, IO<Unit> run) = Join(node.Key, held.Port, held.Receives, lifted);
               return (held.Port.Section, Row: Row.Run<Graph>(held.Port.Title, _ => run >> Chose(node.Key) >> Emptied(query)) with { Key = held.Port.Key, Help = held.Port.Help, Terms = [name] });
           })), Editor.State) {
               Query = query,
               Accessibility = new() { Role = AccessibilityRole.Menu, Label = Say("Graph.Connect", ("from", Named(lifted.Port)), ("to", node.Title)) },
               BoxSizing = Editor.ConnectionMenu,
           };

    internal Option<View> Adding(Option<Bound<SessionLayout>> layout) {
        Option<Bound<string>> query = layout.Map(static held => held.Query(Adder));
        Seq<GraphNode> offered = Editor.Rewires ? Editor.Offered(Graph) : [];
        return offered.IsEmpty ? None : Some<View>(new View.Opening(new View.Layers(new View.Layers { Style = StyleRole.Add }), () => new Menu<Graph>(
            Sectioned(offered.Filter(node => Graph.Fits(node, Selected.Lead)).Map(node => (Node: node, Item: Editor.Face(node))).Filter(static row => !row.Item.Omitted).Map(row => (row.Item.Section,
                Row: Row.Run<Graph>(row.Item.Name, _ => Committed(Selected.Lead.IfNone(Adder), Say("Graph.Added", ("node", row.Node.Title)), held => held.Added(row.Node, Selected.Lead)) >> Chose(row.Node.Key) >> Emptied(query)) with {
                    Key = row.Node.Kind.IfNone(row.Node.Key),
                    Help = row.Item.Note,
                    Terms = row.Item.Terms,
                    Appearance = row.Item.Appearance,
                }))), Editor.State) { Query = query }) {
            Key = Adder,
            Style = new(StyleRole.Button) { States = [StyleState.Borderless] },
            Behavior = Behavior.None with { Help = new View.Text(Say("Graph.Add")) { Role = TypeRole.Note } },
            Accessibility = new() { Role = AccessibilityRole.MenuButton, Label = Say("Graph.Add"), Shortcut = new Shortcut.Pressed('a') { Modifiers = KeyModifiers.Shift } },
        });
    }

    private Seq<(Port Port, bool Receives)> Fitting(GraphNode node, (PortKey Port, Option<Key> Wire) lifted)
        => (from slot in (node with { Inputs = toSeq((node.Inputs + Editor.Inputs(node)).DistinctBy(static port => port.Key)) }).Slots
            let link = Link(slot.Key, slot.Receives, lifted)
            let wire = link.Wire
            where link.Replacing.ForAll(prior => prior.From != wire.From || prior.To != wire.To) && (Graph.Schema.SelfLoops || wire.From.Node != wire.To.Node)
                && Graph.Permits(wire.From, wire.To, link.Replacing.Map(static prior => prior.Identity))
            from source in (wire.From == slot.Key ? Some(slot) : Graph.FindSlot(wire.From)).ToSeq()
            from target in (wire.To == slot.Key ? Some(slot) : Graph.FindSlot(wire.To)).ToSeq()
            where source.Emits && target.Receives && Graph.Schema.Accepts(source.Port, target.Port).IsSucc
            select (slot.Port, slot.Receives)).Strict();

    private static IO<Unit> Emptied(Option<Bound<string>> query) => query.Map(static words => words.Write(EditPhase.Commit, "")).IfNone(unitIO);

    private static Seq<Row<Graph>> Sectioned(Seq<(Option<string> Section, Command<Graph>.Run Row)> rows)
        => toSeq(rows.AsEnumerable().GroupBy(static row => row.Section)).Bind(static section => {
            Seq<Row<Graph>> held = toSeq(section).Map<Row<Graph>>(static row => row.Row).Strict();
            return section.Key.Match(Some: title => Seq<Row<Graph>>(new Group<Graph>(held) { Name = title }), None: () => held);
        });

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
                    ? Some<Interaction>(new Interaction.Press(_ => Chose(key)) { Delete = Editor.Rewires && Graph.IsLoose(wire) ? Some(Disconnected(wire)) : None }) : None,
                Menu = Editor.Rewires ? Disconnecting(wire).ToSeq() : [],
            },
            Accessibility = Told(key) with {
                Role = AccessibilityRole.Link,
                Label = Say("Graph.Connection", Ends(wire)),
                Value = wire.Description || wire.Label || route.Match<Option<string>>(Succ: static _ => None, Fail: error => Worded(error)),
            },
        };
    }

    private View.Mark Line(Wire wire, Fin<WireRoute> route, HashSet<StyleState> states)
        => new(route.Map(static held => held.Path).IfFail(static _ => new Figure.Path([]))) {
            Key = wire.Identity,
            Style = new(StyleRole.Wire) {
                Series = (Graph.FindPort(wire.From) || Graph.FindPort(wire.To)).Map(port => Series(port.Type)),
                States = route.IsFail ? states.TryAdd(StyleState.Refused) : states,
            },
        };

    private DataSeries Series(Key type) => new(Graph.TypeOrdinal(type)) { Color = Editor.Colors.Find(type) };

    private IO<Unit> Disconnected(Wire wire) => Committed(wire.Identity, Say("Graph.Disconnect", Ends(wire)), graph => graph.Without(wire.Identity));

    private Option<Command<Unit>> Disconnecting(Wire wire)
        => Graph.IsLoose(wire) ? Some<Command<Unit>>(Row.Run<Unit>(Say("Graph.Disconnect", Ends(wire)), _ => Disconnected(wire))) : None;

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
            .Filter(key => graph.FindFrame(key).IsSome ? Editor.Arranges : Editor.Rewires && graph.FindWire(key).ForAll(graph.IsLoose)).Strict();
        return gone.IsEmpty ? None : Some(new GripEdit<Graph>(graph.Without(gone), toHashMap(gone.Map(static key => (key, Option<Key>.None)))));
    }

    private IO<Unit> Revealed(Edit<Selection> edit)
        => (from chosen in Editor.Chosen.Filter(_ => edit.Phase == EditPhase.Commit && Editor.Navigation.Plane.Settable)
            from lead in edit.From(chosen.Value).ToOption().Bind(static next => next.Lead)
            from box in BoxOf(lead)
            from seen in Seen.Filter(seen => !seen.IntersectsWith(box))
            from plane in Plane.Shifted(new Vector2(box.MidX - seen.MidX, box.MidY - seen.MidY))
            select Editor.Navigation.Plane.Write(EditPhase.Commit, plane)).IfNone(unitIO);

    // --- [EDITS]

    private IO<Unit> Edited(Key at, string name, Edit<Graph> edit)
        => Editor.State.Edited(new Property<Graph, Unit>(at, name, static _ => None), edit with { Fields = edit.Fields.TryAdd(s_edits) });

    private IO<Unit> Committed(Key at, string name, Func<Graph, Fin<Graph>> change) => Edited(at, name, new Edit<Graph>(EditPhase.Commit, change));

    private IO<Unit> Chose(params Seq<Key> keys)
        => Selecting.Map(chosen => chosen.Write(EditPhase.Commit, Selection.Of(Editor.Chosen).Changed(SelectionChange.Replace, keys))).IfNone(unitIO);

    private Command<Unit> Offer(Key at, string name, Func<Graph, Fin<Graph>> change)
        => Row.Run<Unit>(name, _ => Committed(at, name, change));

    // --- [WORDS]

    internal string Say(string message, params Seq<(string Name, MessageValue Value)> arguments) => s_messages.Write(Format.Culture, message, arguments);

    private string Counted(string message, int count) => Say(message, ("count", count));

    private string Named(PortKey port)
        => Format.Listed(Graph.FindSlot(port).Map(static slot => Seq(slot.Node.Title, slot.Port.Title)).IfNone(() => Seq(port.Node.Identifier, port.Port.Identifier)));

    private Seq<(string Name, MessageValue Value)> Ends(Wire wire) => [("from", Named(wire.From)), ("to", Named(wire.To))];

    private string Worded(Error error)
        => error.FoldM(leaf => leaf is Fault<GraphReason> { Subject: string subject, Reason: var refused }
            ? refused.Map(reason => Say("Graph.Refused", ("reason", reason.Key), ("port", subject))).ToSeq() : []).As().Head.IfNone(error.Message);
}
