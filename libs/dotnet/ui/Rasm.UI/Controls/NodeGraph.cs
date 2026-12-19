using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Graph;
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
    public Option<PortDirection> Direction { get; init; }
    public Option<PortCardinality> Cardinality { get; init; }
    public PortSide Side { get; init; } = PortSide.Auto;
    public WireDataStyle DataStyle { get; init; } = WireDataStyle.Item;

    public PortCardinality EffectiveCardinality => Cardinality.IfNone(() => Many ? new PortCardinality.Unlimited() : new PortCardinality.Single());
}

public sealed record Socket(Key Node, Key Port);

public sealed record Wire(Socket From, Socket To) {
    public Option<Key> Id { get; init; }
    public Seq<Vector2> Relays { get; init; }
    public Option<string> Label { get; init; }
    public Option<RouteMode> Routing { get; init; }
    public WireDataStyle DataStyle { get; init; } = WireDataStyle.Item;
    public float HitWidth { get; init; }
    public float Clearance { get; init; }

    public Key Identity => Id.IfNone(() => new Key.Path([From.Node, From.Port, To.Node, To.Port]));
}

public closed record NodeFrame(Key Key, string Title) {
    public bool Collapsed { get; init; }

    public sealed record Members(Key Key, string Title, Seq<Key> Nodes) : NodeFrame(Key, Title);

    public sealed record Bounds(Key Key, string Title, SKRect Frame) : NodeFrame(Key, Title);

    internal Option<SKRect> Framed(HashMap<Key, SKRect> boxes, float margin)
        => this switch {
            Members members => GraphBounds.Enclosing(members.Nodes.Choose(boxes.Find), margin),
            Bounds bounds => bounds.Frame.Standardized,
        };
}

public sealed record GraphNode(Key Key, string Title) {
    public Seq<Port> Inputs { get; init; }
    public Seq<Port> Outputs { get; init; }
    public Option<View> Face { get; init; }
    public Option<Func<GraphLod, View>> Body { get; init; }
    public Option<Vector2> Size { get; init; }
    public Option<Key> Group { get; init; }
    public bool Collapsed { get; init; }
    public Option<int> Rank { get; init; }
    public bool Pinned { get; init; }
    public Option<Icon> Icon { get; init; }
    public HashSet<StyleState> States { get; init; }
}

public sealed record NodeGraph(Seq<GraphNode> Nodes, Vector2 Cell, Part.Navigate Navigation) : View.Component {

    // --- [STATE]

    private static readonly Key s_positions = new Key.Named(nameof(Positions));
    private static readonly Key s_previewWire = new Key.Named("PreviewWire");
    private static readonly Seq<View> s_gridlines = toSeq(PhysicalAxis.Items).Bind(static along => Seq<View>(
        new Mark(new Figure.Grid(along) { Major = false }) { Style = new(StyleRole.GridFine) },
        new Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) }));
    private static readonly Seq<StyleState> s_signals = [StyleState.Refused, StyleState.Warning, StyleState.Good];
    private static readonly Func<Port, Port, bool> s_defaultAccepts = static (output, input) => output.Type.Ordinal == input.Type.Ordinal;

    public long Revision { get; init; }
    public Option<GraphLayoutSession> Session { get; init; }
    public Option<Action> OnLayoutSolved { get; init; }
    public GraphLayoutOptions Layout { get; init; } = GraphLayoutOptions.Default;
    public GraphPolicy Policy { get; init; } = new();
    public Option<Bound<HashMap<Key, Vector2>>> Positions { get; init; }
    public Option<Bound<Seq<Wire>>> Wires { get; init; }
    public Seq<NodeFrame> Frames { get; init; }
    public PhysicalAxis Flow { get; init; } = PhysicalAxis.Horizontal;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Bound<Option<Socket>>> Hovered { get; init; }
    public Option<Bound<Option<GraphFocus>>> Focus { get; init; }
    public Option<Key> ActiveWire { get; init; }
    public Func<Port, Port, bool> Accepts { get; init; } = s_defaultAccepts;
    public Option<Marquee> Marquee { get; init; }
    public bool Snaps { get; init; }
    public bool Minimap { get; init; }
    public Option<Interpolation> Curve { get; init; }

    private PlotPlane Plane => Navigation.Plane.Value.IfNone(() => Navigation.Plane.Default.IfNone(PlotPlane.Cartesian.Unit));

    private Seq<Wire> Wired => Wires.Bind(static wires => wires.Value).IfNone([]);

    private Selection Selected => Selection.Of(Chosen);

    private Option<Socket> Hovering => Hovered.Bind(static hovered => hovered.Value).Bind(identity);

    private Option<GraphFocus> Focused => Focus.Bind(static focus => focus.Value).Bind(identity);

    private GraphSnapshot Snapshot => new(Revision, Nodes, Wired, Frames);

    private GraphPolicy EffectivePolicy => ReferenceEquals(Accepts, s_defaultAccepts) ? Policy : Policy with { Accepts = Accepts };

    private float Clearance => Layout.Clearance.IfNone(() => float.Max(0.1f, float.Min(Cell.X, Cell.Y) * 0.35f));

    private float HitWidth => Layout.HitWidth.IfNone(() => float.Max(0.1f, float.Min(Cell.X, Cell.Y) * 0.25f));

    private GraphLayoutOptions EffectiveLayout => Layout with { Clearance = Clearance, HitWidth = HitWidth };

    // --- [LAYOUT]

    public HashMap<Key, Vector2> Layered => GraphLayoutSolver.ComputePositions(Snapshot, Cell, Plane, Flow, EffectiveLayout);

    public SolvedGraphLayout Solve() {
        GraphSnapshot snapshot = Snapshot;
        Option<HashMap<Key, Vector2>> explicitPositions = Positions.Bind(static positions => positions.Value);
        return Session.Match(
            Some: session => session.Resolve(snapshot, Cell, Plane, Flow, explicitPositions, EffectiveLayout, OnLayoutSolved.ValueUnsafe()),
            None: () => GraphLayoutSolver.Solve(snapshot, Cell, Plane, Flow, explicitPositions, EffectiveLayout));
    }

    public Seq<GraphFocus> TraversalOrder(SolvedGraphLayout solved) {
        Seq<GraphFocus> groups = solved.Frames.Map(static frame => (GraphFocus)new GraphFocus.Group(frame.Frame.Key)).Strict();
        Seq<GraphFocus> nodesAndPorts = solved.OrderedNodes
            .Filter(static placed => !placed.HiddenByCollapsedGroup)
            .Bind(placed => ((GraphFocus)new GraphFocus.Node(placed.Node.Key))
                .Cons(placed.Ports.Map(static port => (GraphFocus)new GraphFocus.Port(port.Socket))))
            .Strict();
        Seq<GraphFocus> activeWires = Wired
            .Filter(wire => Focused.Match(
                Some: target => target switch {
                    GraphFocus.Node node => wire.From.Node == node.NodeKey || wire.To.Node == node.NodeKey,
                    GraphFocus.Port port => wire.From == port.Socket || wire.To == port.Socket,
                    GraphFocus.Wire active => wire.Identity == active.WireId,
                    GraphFocus.Group => true,
                },
                None: static () => true))
            .Map(static wire => (GraphFocus)new GraphFocus.Wire(wire.Identity))
            .Strict();
        return (groups + nodesAndPorts + activeWires).Strict();
    }

    public Option<GraphFocus> StepFocus(SolvedGraphLayout solved, Option<GraphFocus> current, int delta) {
        Seq<GraphFocus> order = TraversalOrder(solved);
        if (order.IsEmpty)
            return None;
        return current.Bind(target => order.FindIndex(item => item == target) switch {
            >= 0 and var index => order.At((index + delta % order.Count + order.Count) % order.Count),
            _ => None,
        }) || (delta < 0 ? order.Last : order.Head);
    }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        SolvedGraphLayout solved = Solve();

        Part.Navigate navigation = Navigation with {
            Plane = Navigation.Plane with { Default = Overview(solved) || Navigation.Plane.Default },
        };

        Option<SKRect> viewport = from across in Plane.Dimension(PhysicalAxis.Horizontal)
                                  from down in Plane.Dimension(PhysicalAxis.Vertical)
                                  let seen = new SKRect(across.Domain.From, down.Domain.From, across.Domain.To, down.Domain.To).Standardized
                                  select SKRect.Inflate(seen, float.Max(Cell.X, seen.Width * 0.25f), float.Max(Cell.Y, seen.Height * 0.25f));

        float cellPixels = Plane.Dimension(PhysicalAxis.Horizontal)
            .Map(axis => context.Width * Cell.X / float.Max(1e-4f, MathF.Abs(axis.Domain.Span)))
            .IfNone(64f);
        GraphLod lod = GraphLod.FromCellPixels(cellPixels);

        HashSet<Key> visibleNodeKeys = viewport.Match(
            Some: rect => toHashSet(solved.NodeIndex.Query(rect)),
            None: () => toHashSet(solved.OrderedNodes.Filter(static placed => !placed.HiddenByCollapsedGroup).Map(static placed => placed.Node.Key)));
        HashSet<Key> keptNodeKeys = visibleNodeKeys
            .Union(Selected.Ordered)
            .Union(Focused.Bind(static target => target switch {
                GraphFocus.Node node => Some(node.NodeKey),
                GraphFocus.Port port => Some(port.Socket.Node),
                GraphFocus.Wire or GraphFocus.Group => None,
            }).ToSeq());

        HashMap<Key, View> faces = toHashMap(solved.OrderedNodes.Choose(held => {
            if (held.HiddenByCollapsedGroup || !keptNodeKeys.Contains(held.Node.Key))
                return Option<(Key, View)>.None;

            bool onscreen = visibleNodeKeys.Contains(held.Node.Key);
            View content = onscreen
                ? BuildNodeContent(held, solved, lod, context)
                : new Layers();
            return (held.Node.Key, Faced(held, content, context));
        }));

        HashMap<Key, SKRect> boxes = toHashMap(solved.OrderedNodes
            .Filter(static held => !held.HiddenByCollapsedGroup)
            .Map(static held => (held.Node.Key, held.Box)));
        Seq<RoutedWire> visibleWires = viewport.Match(
            Some: solved.VisibleWires,
            None: () => toSeq(solved.Wires.Values).Strict());

        return new Layers(
            new Plotted(Plane, new Pinned(Plane.Center, Dragged(solved, faces, boxes, visibleWires, context))) {
                Style = new(StyleRole.Well),
                Behavior = Behavior.None with { Part = navigation },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Group,
                    Label = string.Create(context.Format.Culture, $"Graph ({Nodes.Count} nodes, {Wired.Count} connections)"),
                    Help = Focused.Map(target => target switch {
                        GraphFocus.Node node => $"Focused node {node.NodeKey.Identifier}",
                        GraphFocus.Port port => $"Focused port {port.Socket.Node.Identifier}.{port.Socket.Port.Identifier}",
                        GraphFocus.Wire wire => $"Focused connection {wire.WireId.Identifier}",
                        GraphFocus.Group group => $"Focused group {group.FrameKey.Identifier}",
                    }),
                },
            }.Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq(new Flex(PhysicalAxis.Horizontal, navigation.Zooms) { Align = UnitPoint.TopTrailing }.Stretched(PhysicalAxis.Horizontal), new Layers().Grown())
                + (Minimap ? Seq(new Flex(PhysicalAxis.Horizontal, navigation.Overview(solved.OrderedNodes
                    .Filter(static held => !held.HiddenByCollapsedGroup)
                    .Choose(held => Figure.Region.Spanning(held.Box.Left, held.Box.Right, held.Box.Top, held.Box.Bottom)
                        .Map(region => (View)new Mark(region) { Style = new(StyleRole.Card) { States = Selected.Holds(held.Node.Key) ? [StyleState.Chosen] : [] } })))) {
                    Style = new(StyleRole.Hud),
                    Align = UnitPoint.BottomTrailing,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = "Graph overview" },
                }.Stretched(PhysicalAxis.Horizontal)) : [])).Grown()).Grown();
    }

    private View Dragged(SolvedGraphLayout solved, HashMap<Key, View> faces, HashMap<Key, SKRect> boxes, Seq<RoutedWire> visibleWires, Context context) {
        HashMap<Key, Wire> wiresById = Wired.Fold(HashMap<Key, Wire>(), static (map, wire) => map.TryAdd(wire.Identity, wire));
        Seq<View> frameViews = solved.Frames.Choose(held => Figure.Region.Spanning(held.Box.Left, held.Box.Right, held.Box.Top, held.Box.Bottom).Map(region => (View)new Layers(
            new Mark(region) { Style = new(StyleRole.Group) { States = Focused == Some<GraphFocus>(new GraphFocus.Group(held.Frame.Key)) ? [StyleState.Highlighted] : [] } },
            new Mark(new Figure.Label(new Figure.Path([new Vector2(held.Box.Left, Headed(held.Box)), new Vector2(held.Box.Right, Headed(held.Box))]), [held.Frame.Title])) {
                Style = new(StyleRole.Group),
            }) {
            Key = held.Frame.Key,
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = held.Frame.Title,
                Expanded = !held.Collapsed,
                Value = new AccessValue.Text(string.Create(context.Format.Culture, $"{held.Members.Count} nodes")),
            },
        })).Strict();

        Seq<View> wireViews = visibleWires.Choose(routed => wiresById.Find(routed.WireId).Bind(wire => solved.Ports.Find(wire.From).Map(start => {
            bool highlighted = Selected.Holds(wire.From.Node)
                || Selected.Holds(wire.To.Node)
                || ActiveWire == Some(wire.Identity)
                || Focused == Some<GraphFocus>(new GraphFocus.Wire(wire.Identity))
                || Hovering.Exists(socket => socket == wire.From || socket == wire.To);
            HashSet<StyleState> states = highlighted ? [StyleState.Highlighted] : [];
            return WireView(routed, start.Port.Type, wire.DataStyle, wire.Label, wire.Relays.IsEmpty, states);
        }))).Strict();

        Bound<HashMap<Key, Vector2>> bound = Positions.IfNone(() => new Bound<HashMap<Key, Vector2>>(s_positions, nameof(Positions), None, static _ => unitIO)) with {
            Value = solved.Positions,
        };
        return new Part.Drag<HashMap<Key, Vector2>>(bound, Gripped) {
            Chosen = Chosen,
            Marquee = Marquee,
            Snaps = Snaps,
            Face = (key, _) => faces.Find(key).IfNone(static () => new Layers()),
            Span = key => boxes.Find(key).Map(static box => new Vector2(box.Width, box.Height)),
        }.Drawn(Plane, s_gridlines + frameViews + wireViews) with {
            Behavior = Behavior.None with { Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) => Detached(transfer, wires))) },
        };
    }

    private Grips<HashMap<Key, Vector2>> Gripped
        => new(held => Nodes.Choose(node => held.Find(node.Key).Map(at => new Grip(node.Key, at))),
            (held, targets, _) => (Positions.Exists(static positions => positions.Settable) ? held.AddOrUpdateRange(targets.Map(static target => (target.Key, target.At))) : held, []));

    // --- [FACES]

    private View BuildNodeContent(PlacedGraphNode held, SolvedGraphLayout solved, GraphLod lod, Context context) {
        if (lod == GraphLod.Minimal)
            return Header(held.Node);

        View ports = Ported(held.Ports, solved, context);
        if (held.Node.Collapsed)
            return new Layers(Header(held.Node), ports);

        View body = (held.Node.Body.Map(build => build(lod))
            || (lod == GraphLod.Detailed ? held.Node.Face : None))
            .IfNone(() => lod == GraphLod.Detailed ? Labeled(held.Node, Fraction.Clamped(1f / Rows(held.Node))) : Header(held.Node));
        return new Fitted(
            new Layers(body, ports),
            new Layers(Header(held.Node), ports),
            ports) {
            Along = PhysicalAxis.Vertical,
        };
    }

    private View Faced(PlacedGraphNode held, View content, Context context) {
        bool isSelected = Selected.Holds(held.Node.Key);
        bool isFocused = Focused == Some<GraphFocus>(new GraphFocus.Node(held.Node.Key));
        HashSet<StyleState> states = held.Node.States;
        if (isSelected)
            states = states.TryAdd(StyleState.Chosen);
        if (isFocused)
            states = states.TryAdd(StyleState.Highlighted);

        int connectedCount = Wired.Count(wire => wire.From.Node == held.Node.Key || wire.To.Node == held.Node.Key);
        return content with {
            Style = new(StyleRole.Card) { States = states },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = held.Node.Title,
                Expanded = !held.Node.Collapsed,
                Value = new AccessValue.Text(string.Create(context.Format.Culture, $"{held.Node.Inputs.Count} inputs, {held.Node.Outputs.Count} outputs, {connectedCount} connections")),
            },
        };
    }

    private Flex Labeled(GraphNode node, Fraction share)
        => new(PhysicalAxis.Vertical, Seq<View>(Header(node) with { BoxSizing = BoxSizing.Content with { Height = new Sizing.Share(share) } })
            + toSeq(Enumerable.Range(0, Rows(node) - 1)).Map(index => (View)new Flex(
                PhysicalAxis.Horizontal,
                Labeled(node.Inputs.At(index), TextAlignment.Left),
                Labeled(node.Outputs.At(index), TextAlignment.Right)) {
                Style = new(StyleRole.ListRow),
                BoxSizing = BoxSizing.Content with { Height = new Sizing.Share(share) },
            }));

    private static Flex Header(GraphNode node)
        => new(PhysicalAxis.Horizontal,
            node.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
            + Seq(new Text(node.Title) { Role = TypeRole.Label, MaxLines = 1, Spoken = Accessible.Derived with { Role = AccessRole.Heading } }.Stretched(PhysicalAxis.Horizontal))
            + (node.States.Contains(StyleState.Busy)
                ? Some<View>(new ProgressIndicator(new Progress.Waiting()) { Form = ControlForm.Gauge })
                : s_signals.Find(node.States.Contains).Map(static signal => (View)new Layers { Style = new(StyleRole.Status) { States = [signal] } })).ToSeq()) {
            Style = new(StyleRole.Header),
        };

    private static View Labeled(Option<Port> port, TextAlignment alignment)
        => port.Bind(static held => held.Name).Map(name => (View)new Text(name) { MaxLines = 1, Alignment = alignment }).IfNone(static () => new Layers()).Stretched(PhysicalAxis.Horizontal);

    private View Ported(Seq<PortAnchor> owned, SolvedGraphLayout solved, Context context)
        => new Plotted(PlotPlane.Cartesian.Unit, owned.Map(slot => {
            bool isHighlighted = Hovering == Some(slot.Socket) || Focused == Some<GraphFocus>(new GraphFocus.Port(slot.Socket));
            int attachedCount = Wired.Count(wire => wire.From == slot.Socket || wire.To == slot.Socket);
            Option<Wire> liftWire = !slot.Direction.CanEmit
                ? Attached(slot.Socket).Find(wire => ActiveWire == Some(wire.Identity)) || Attached(slot.Socket).Last
                : ActiveWire.Bind(id => Wired.Find(wire => wire.Identity == id && wire.From == slot.Socket));
            Socket previewStart = !slot.Direction.CanEmit ? liftWire.Map(static wire => wire.From).IfNone(slot.Socket) : slot.Socket;
            string directionName = slot.Direction.Switch(
                input: static () => "input",
                output: static () => "output",
                bidirectional: static () => "bidirectional");
            string cardinalityName = slot.Port.EffectiveCardinality switch {
                PortCardinality.Single => "single",
                PortCardinality.Unlimited => "many",
                PortCardinality.Bounded bounded => string.Create(context.Format.Culture, $"max {bounded.Max}"),
            };
            return new Pinned(slot.Unit, new Layers {
                Key = slot.Socket.Port,
                Style = new(StyleRole.Port) { Series = slot.Port.Type, States = isHighlighted ? [StyleState.Highlighted] : [] },
                Behavior = Behavior.None with {
                    Part = new Part.Choose([slot.Socket.Port], Pressing(slot.Socket)) {
                        Hovered = Hovered.Map<Func<Option<Key>, IO<Unit>>>(hovered => over => hovered.Write(EditPhase.Preview, over.Map(_ => slot.Socket))),
                    },
                    Lift = Wires.Filter(static wires => wires.Settable).Map(_ => Lift.Of(ports => new Transfer.Keys(ports.Map(port =>
                        liftWire.Match(
                            Some: wire => Seq(slot.Socket.Node, port, wire.Identity),
                            None: () => Seq(slot.Socket.Node, port))))) with {
                        Preview = solved.Ports.Find(previewStart)
                            .Map<Func<Vector2, View>>(_ => pointer => {
                                Option<Socket> snapped = solved.HitPort(pointer, float.Max(Clearance, HitWidth));
                                RoutedWire preview = solved.RoutePreview(s_previewWire, previewStart, pointer, snapped, Layout.Routing, Clearance, HitWidth);
                                return WireView(preview, slot.Port.Type, slot.Port.DataStyle, None, plainEndpoints: true, [StyleState.Highlighted]);
                            }),
                    }),
                    Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) => Connected(transfer, slot.Socket, wires))),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Handle,
                    Label = slot.Port.Name || slot.Socket.Port.Identifier,
                    Value = new AccessValue.Text(string.Create(context.Format.Culture, $"{directionName}, {cardinalityName}, {attachedCount} connected")),
                },
            }) { Align = UnitPoint.Center };
        })).Grown();

    private Bound<Selection> Pressing(Socket socket)
        => new(socket.Port, socket.Port.Identifier, Some<Selection>(new Selection.One(None)),
            edit => Chosen.Filter(static chosen => chosen.Settable).Map(chosen => chosen.Write(edit.Phase, Selected.Navigated(Nodes.Map(static node => node.Key), socket.Node, extend: false)))
                .IfNone(unitIO)
                .Bind(_ => Focus.Filter(static focus => focus.Settable).Map(focus => focus.Write(edit.Phase, Some<GraphFocus>(new GraphFocus.Port(socket)))).IfNone(unitIO))) {
            Settable = Chosen.Exists(static chosen => chosen.Settable) || Focus.Exists(static focus => focus.Settable),
        };

    // --- [WIRES]

    private View WireView(RoutedWire routed, DataSeries type, WireDataStyle dataStyle, Option<string> label, bool plainEndpoints, HashSet<StyleState> marks) {
        HashSet<StyleState> styledStates = dataStyle.Switch(
            marks,
            item: static states => states,
            list: static states => states.TryAdd(StyleState.Changed),
            tree: static states => states.TryAdd(StyleState.Changed),
            graft: static states => states.TryAdd(StyleState.Warning),
            flatten: static states => states.TryAdd(StyleState.Good));
        return routed switch {
            RoutedWire.Routed path => BuildRoutedView(path, type, label, styledStates),
            RoutedWire.NoRoute missing => new Mark(new Figure.Path([])) {
                Key = missing.WireId,
                Style = new(StyleRole.Wire) { Series = type, States = styledStates.TryAdd(StyleState.Refused) },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Link,
                    Label = label || $"{missing.From.Node.Identifier}.{missing.From.Port.Identifier} to {missing.To.Node.Identifier}.{missing.To.Port.Identifier}",
                    Value = new AccessValue.Text(missing.Reason.Message),
                },
            },
        };

        View BuildRoutedView(RoutedWire.Routed path, DataSeries series, Option<string> wireLabel, HashSet<StyleState> states) {
            Figure.Path figure = Curve.Filter(_ => path.IsCubic && plainEndpoints && path.Points.Count >= 2)
                .Map(interp => new Figure.Path([path.Points[0], path.Points[^1]]) { Interpolation = interp })
                .IfNone(() => path.ToFigure());
            Mark line = new(figure) {
                Key = path.WireId,
                Style = new(StyleRole.Wire) { Series = series, States = states },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Link,
                    Label = wireLabel || $"{path.From.Node.Identifier}.{path.From.Port.Identifier} to {path.To.Node.Identifier}.{path.To.Port.Identifier}",
                    Value = new AccessValue.Text(dataStyle.Switch(
                        item: static () => "item",
                        list: static () => "list",
                        tree: static () => "tree",
                        graft: static () => "graft",
                        flatten: static () => "flatten")),
                },
            };
            return wireLabel.Bind(text => path.LabelAt.Map(at => (View)new Layers(
                line,
                new Plotted(Plane, new Pinned(at, new Text(text) { Role = TypeRole.Note, Style = new(StyleRole.Tag) }) { Align = UnitPoint.Center }).Grown())))
                .IfNone(line);
        }
    }

    private Fin<IO<Unit>> Connected(Transfer transfer, Socket target, Bound<Seq<Wire>> wires) {
        GraphSnapshot snapshot = Snapshot;
        return from lifted in Source(transfer).ToFin(Fault.Of(UIReason.Unfit, transfer))
               from start in snapshot.FindSocket(lifted.Socket).ToFin(Fault.Of(UIReason.Missing, lifted.Socket))
               from end in snapshot.FindSocket(target).ToFin(Fault.Of(UIReason.Missing, target))
               let existingWire = !start.Direction.CanEmit && !end.Direction.CanEmit
                   ? lifted.WireId.Bind(id => Wired.Find(wire => wire.Identity == id && wire.To == lifted.Socket)) || Attached(lifted.Socket).Last
                   : None
               let edit = existingWire.Match<GraphEdit>(
                   Some: moved => new GraphEdit.Reconnect(moved.Identity, To: target),
                   None: () => start.Direction.CanEmit && end.Direction.CanReceive
                       ? new GraphEdit.Connect(new Wire(lifted.Socket, target) { Id = NextWireId(lifted.Socket, target) })
                       : new GraphEdit.Connect(new Wire(target, lifted.Socket) { Id = NextWireId(target, lifted.Socket) }))
               from next in EffectivePolicy.Apply(snapshot, snapshot.Revision, edit)
               select wires.Write(EditPhase.Commit, next.Wires);
    }

    private Fin<IO<Unit>> Detached(Transfer transfer, Bound<Seq<Wire>> wires) {
        GraphSnapshot snapshot = Snapshot;
        return from lifted in Source(transfer).ToFin(Fault.Of(UIReason.Unfit, transfer))
               from targetWire in (lifted.WireId.Bind(id => Wired.Find(wire => wire.Identity == id))
                   || ActiveWire.Bind(id => Wired.Find(wire => wire.Identity == id && (wire.From == lifted.Socket || wire.To == lifted.Socket)))
                   || Attached(lifted.Socket).Last).ToFin(Fault.Of(UIReason.Missing, lifted.Socket))
               from next in EffectivePolicy.Apply(snapshot, snapshot.Revision, new GraphEdit.Disconnect(targetWire.Identity))
               select wires.Write(EditPhase.Commit, next.Wires);
    }

    private Option<Key> NextWireId(Socket from, Socket to)
        => EffectivePolicy.Duplicates == DuplicateEdgePolicy.AllowParallel
            ? toSeq(Enumerable.Range(0, Wired.Count + 1)
                .Select(index => (Key)new Key.Path([from.Node, from.Port, to.Node, to.Port, new Key.Ordinal((uint)index)])))
                .Find(id => !Wired.Exists(wire => wire.Identity == id))
            : None;

    private Seq<Wire> Attached(Socket socket) => Wired.Filter(wire => wire.To == socket).Strict();

    private static Option<(Socket Socket, Option<Key> WireId)> Source(Transfer transfer)
        => transfer switch {
            Transfer.Keys keys => keys.Paths.Head.Bind(static path => path.Count switch {
                >= 3 => from node in path.At(path.Count - 3)
                        from port in path.At(path.Count - 2)
                        from wireId in path.Last
                        select (new Socket(node, port), Some(wireId)),
                2 => from node in path.Head
                     from port in path.Last
                     select (new Socket(node, port), Option<Key>.None),
                _ => Option<(Socket, Option<Key>)>.None,
            }),
            Transfer.Files or Transfer.Text or Transfer.Color => None,
        };

    // --- [GEOMETRY]

    private int Rows(GraphNode node) => node.Collapsed ? 1 : Flow == PhysicalAxis.Horizontal ? 1 + int.Max(node.Inputs.Count, node.Outputs.Count) : 1;

    private float Headed(SKRect box) => Plane.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f) ? box.Bottom : box.Top;

    private Option<PlotPlane> Overview(SolvedGraphLayout solved)
        => from content in solved.Bounds.Map(rect => SKRect.Inflate(rect, Cell.Y, Cell.Y))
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
}
