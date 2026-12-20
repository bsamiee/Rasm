using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Graph;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.Presentation.Controls;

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

    internal Seq<(Port Port, PortDirection Direction, bool Output, int Index, int Count)> Slots
        => Inputs.Map((port, index) => (port, port.Direction.IfNone(PortDirection.Input), false, index, Inputs.Count))
            + Outputs.Map((port, index) => (port, port.Direction.IfNone(PortDirection.Output), true, index, Outputs.Count));

    internal int Rows(PhysicalAxis flow) => !Collapsed && flow == PhysicalAxis.Horizontal ? 1 + int.Max(Inputs.Count, Outputs.Count) : 1;

    internal Vector2 Measure(Vector2 cell, PhysicalAxis flow)
        => Collapsed ? cell : Size.Filter(static size => Figure.Placeable(size) && size.X > 0f && size.Y > 0f)
            .IfNone(() => cell with { Y = cell.Y * Rows(flow) });
}

public sealed record NodeGraph(Seq<GraphNode> Nodes, Vector2 Cell, Part.Navigate Navigation) : View.Component {

    // --- [STATE]

    private static readonly Key s_positions = new Key.Named(nameof(Positions));
    private static readonly Key s_previewWire = new Key.Named("PreviewWire");
    private static readonly Seq<View> s_gridlines = toSeq(PhysicalAxis.Items).Bind(static along => Seq<View>(
        new Mark(new Figure.Grid(along) { Major = false }) { Style = new(StyleRole.GridFine) },
        new Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) }));
    private static readonly Seq<StyleState> s_signals = [StyleState.Refused, StyleState.Warning, StyleState.Good];
    private static readonly GraphPolicy s_defaultPolicy = new();

    public long Revision { get; init; }
    public Option<GraphLayoutSession> Session { get; init; }
    public Option<Action> OnLayoutSolved { get; init; }
    public GraphLayoutOptions Layout { get; init; } = GraphLayoutOptions.Default;
    public GraphPolicy Policy { get; init; } = s_defaultPolicy;
    public Option<Bound<HashMap<Key, Vector2>>> Positions { get; init; }
    public Option<Bound<Seq<Wire>>> Wires { get; init; }
    public Seq<NodeFrame> Frames { get; init; }
    public PhysicalAxis Flow { get; init; } = PhysicalAxis.Horizontal;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Bound<Option<Socket>>> Hovered { get; init; }
    public Option<Bound<Option<GraphFocus>>> Focus { get; init; }
    public Option<Key> ActiveWire { get; init; }
    public Func<Port, Port, bool> Accepts { get; init; } = s_defaultPolicy.Accepts;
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

    private GraphPolicy EffectivePolicy => ReferenceEquals(Accepts, s_defaultPolicy.Accepts) ? Policy : Policy with { Accepts = Accepts };

    // --- [LAYOUT]

    public HashMap<Key, Vector2> Layered => GraphLayoutSolver.ComputePositions(Snapshot, Cell, Plane, Flow, Layout);

    public SolvedGraphLayout Solve() {
        GraphSnapshot snapshot = Snapshot;
        Option<HashMap<Key, Vector2>> explicitPositions = Positions.Bind(static positions => positions.Value);
        return Session.Match(
            Some: session => session.Resolve(snapshot, Cell, Plane, Flow, explicitPositions, Layout, OnLayoutSolved.ValueUnsafe()),
            None: () => GraphLayoutSolver.Solve(snapshot, Cell, Plane, Flow, explicitPositions, Layout));
    }

    public Seq<GraphFocus> TraversalOrder(SolvedGraphLayout solved) {
        GraphSnapshot snapshot = solved.Snapshot;
        Seq<Wire> wires = Focused.Map(target => target switch {
            GraphFocus.Node node => snapshot.ConnectedToNode(node.NodeKey),
            GraphFocus.Port port => snapshot.ConnectedTo(port.Socket),
            GraphFocus.Wire active => snapshot.Wires.Filter(wire => wire.Identity == active.WireId),
            GraphFocus.Group => snapshot.Wires,
        }).IfNone(snapshot.Wires);
        return [
            .. solved.Frames.Map(static frame => new GraphFocus.Group(frame.Frame.Key)),
            .. solved.Shown.Bind(static placed => new GraphFocus.Node(placed.Node.Key)
                .Cons(placed.Ports.Map<GraphFocus>(static port => new GraphFocus.Port(port.Socket)))),
            .. wires.Map(static wire => new GraphFocus.Wire(wire.Identity)),
        ];
    }

    public Option<GraphFocus> StepFocus(SolvedGraphLayout solved, Option<GraphFocus> current, int delta) {
        Seq<GraphFocus> order = TraversalOrder(solved);
        return current.Map(target => order.AsSpan().IndexOf(target)).Filter(static index => index >= 0)
            .Bind(index => order.At((int)(((long)index + delta % order.Count + order.Count) % order.Count)))
            || (delta < 0 ? order.Last : order.Head);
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
            None: () => toHashSet(solved.Shown.Map(static placed => placed.Node.Key)));
        HashSet<Key> keptNodeKeys = visibleNodeKeys
            .Union(Selected.Ordered)
            .Union(Focused.Bind(static target => target switch {
                GraphFocus.Node node => Some(node.NodeKey),
                GraphFocus.Port port => Some(port.Socket.Node),
                GraphFocus.Wire or GraphFocus.Group => None,
            }).ToSeq());

        HashMap<Key, View> faces = toHashMap(from held in solved.Shown
                                             where keptNodeKeys.Contains(held.Node.Key)
                                             select (held.Node.Key, Faced(held, solved, lod, context, visibleNodeKeys.Contains(held.Node.Key))));
        Seq<RoutedWire> visibleWires = viewport.Match(
            Some: solved.VisibleWires,
            None: () => toSeq(solved.Wires.Values).Strict());

        return new Layers(
            new Plotted(Plane, new Pinned(Plane.Center, Dragged(solved, faces, visibleWires, context))) {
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
                + (Minimap ? Seq(new Flex(PhysicalAxis.Horizontal, navigation.Overview(solved.Shown
                    .Choose(held => Figure.Region.Spanning(held.Box.Left, held.Box.Right, held.Box.Top, held.Box.Bottom)
                        .Map(region => (View)new Mark(region) { Style = new(StyleRole.Card) { States = Selected.Holds(held.Node.Key) ? [StyleState.Chosen] : [] } })))) {
                    Style = new(StyleRole.Hud),
                    Align = UnitPoint.BottomTrailing,
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = "Graph overview" },
                }.Stretched(PhysicalAxis.Horizontal)) : [])).Grown()).Grown();
    }

    private View Dragged(SolvedGraphLayout solved, HashMap<Key, View> faces, Seq<RoutedWire> visibleWires, Context context) {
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

        Seq<View> wireViews = visibleWires.Choose(routed => solved.Connections.Find(routed.WireId).Map(wire => {
            bool highlighted = Selected.Holds(wire.From.Node)
                || Selected.Holds(wire.To.Node)
                || ActiveWire == Some(routed.WireId)
                || Focused == Some<GraphFocus>(new GraphFocus.Wire(routed.WireId))
                || Hovering.Exists(socket => socket == wire.From || socket == wire.To);
            Option<DataSeries> type = (solved.Ports.Find(wire.From) || solved.Ports.Find(wire.To)).Map(static port => port.Port.Type);
            return WireView(routed, type, wire.DataStyle, wire.Label, wire.Relays.IsEmpty, highlighted ? [StyleState.Highlighted] : []);
        })).Strict();

        Bound<HashMap<Key, Vector2>> bound = Positions.IfNone(() => new Bound<HashMap<Key, Vector2>>(s_positions, nameof(Positions), None, static _ => unitIO)) with {
            Value = solved.Positions,
        };
        View layer = new Part.Drag<HashMap<Key, Vector2>>(bound, new Grips<HashMap<Key, Vector2>>(
            held => solved.Shown.Choose(node => held.Find(node.Node.Key).Map(at => new Grip(node.Node.Key, at))),
            (held, targets, _) => (bound.Settable ? held.AddOrUpdateRange(targets.Map(static target => (target.Key, target.At))) : held, []))) {
            Chosen = Chosen,
            Marquee = Marquee,
            Snaps = Snaps,
            Face = (key, _) => faces.Find(key).IfNone(static () => new Layers()),
            Span = key => solved.Nodes.Find(key).Map(static held => new Vector2(held.Box.Width, held.Box.Height)),
        }.Drawn(Plane, s_gridlines + frameViews + wireViews);
        return layer with {
            Behavior = layer.Behavior with { Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) => Detached(transfer, wires))) },
        };
    }

    // --- [FACES]

    private View BuildNodeContent(PlacedGraphNode held, SolvedGraphLayout solved, GraphLod lod, Context context) {
        if (lod == GraphLod.Minimal)
            return Header(held.Node);

        View ports = Ported(held.Ports, solved, context);
        if (held.Node.Collapsed)
            return new Layers(Header(held.Node), ports);

        View body = (held.Node.Body.Map(build => build(lod))
            || (lod == GraphLod.Detailed ? held.Node.Face : None))
            .IfNone(() => lod == GraphLod.Detailed ? Labeled(held.Node, Fraction.Clamped(1f / held.Node.Rows(Flow))) : Header(held.Node));
        return new Fitted(
            new Layers(body, ports),
            new Layers(Header(held.Node), ports),
            ports) {
            Along = PhysicalAxis.Vertical,
        };
    }

    private View Faced(PlacedGraphNode held, SolvedGraphLayout solved, GraphLod lod, Context context, bool visible) {
        GraphNode node = held.Node;
        HashSet<StyleState> states = Selected.Holds(node.Key) ? node.States.TryAdd(StyleState.Chosen) : node.States;
        bool focused = Focused == Some<GraphFocus>(new GraphFocus.Node(node.Key));
        int count = solved.Degrees.Find(node.Key).IfNone(0);
        View content = visible ? BuildNodeContent(held, solved, lod, context) : new Layers();
        return content with {
            Style = new(StyleRole.Card) { States = focused ? states.TryAdd(StyleState.Highlighted) : states },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = node.Title,
                Expanded = !node.Collapsed,
                Value = new AccessValue.Text(string.Create(context.Format.Culture, $"{node.Inputs.Count} inputs, {node.Outputs.Count} outputs, {count} connections")),
            },
        };
    }

    private Flex Labeled(GraphNode node, Fraction share)
        => new(PhysicalAxis.Vertical, Seq<View>(Header(node) with { BoxSizing = BoxSizing.Content with { Height = new Sizing.Share(share) } })
            + toSeq(Enumerable.Range(0, node.Rows(Flow) - 1)).Map(index => (View)new Flex(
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
            Seq<Wire> attached = toSeq(solved.Attached[slot.Socket]);
            Option<Wire> active = ActiveWire.Bind(id => attached.Find(wire => wire.Identity == id));
            Option<Wire> liftWire = slot.Direction.CanEmit ? active : active || attached.Last;
            Socket previewStart = liftWire.Map(static wire => wire.From).IfNone(slot.Socket);
            string directionName = slot.Direction.Map(input: "input", output: "output", bidirectional: "bidirectional");
            string cardinalityName = slot.Port.EffectiveCardinality switch {
                PortCardinality.Single => "single",
                PortCardinality.Unlimited => "many",
                PortCardinality.Bounded bounded => string.Create(context.Format.Culture, $"max {bounded.Max}"),
            };
            return new Pinned(slot.Unit with { Y = 1f - slot.Unit.Y }, new Layers {
                Key = slot.Socket.Port,
                Style = new(StyleRole.Port) { Series = slot.Port.Type, States = isHighlighted ? [StyleState.Highlighted] : [] },
                Behavior = Behavior.None with {
                    Part = new Part.Choose([slot.Socket.Port], Pressing(slot.Socket)) {
                        Hovered = Hovered.Map<Func<Option<Key>, IO<Unit>>>(hovered => over => hovered.Write(EditPhase.Preview, over.Map(_ => slot.Socket))),
                    },
                    Lift = Wires.Filter(static wires => wires.Settable).Map(_ => Lift.Of(ports => new Transfer.Keys(ports.Map(port =>
                        Seq(slot.Socket.Node, port) + liftWire.Map(static wire => wire.Identity).ToSeq()))) with {
                        Preview = solved.Ports.Find(previewStart)
                            .Map<Func<Vector2, View>>(_ => pointer => {
                                (float clearance, float width) = Layout.WireSize(Cell);
                                Option<Socket> snapped = solved.HitPort(pointer, float.Max(clearance, width));
                                RoutedWire preview = solved.RoutePreview(s_previewWire, previewStart, pointer, snapped, Layout.Routing, clearance, width);
                                return WireView(preview, slot.Port.Type, slot.Port.DataStyle, None, plainEndpoints: true, [StyleState.Highlighted]);
                            }),
                    }),
                    Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) => Connected(transfer, slot.Socket, wires))),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Handle,
                    Label = slot.Port.Name || slot.Socket.Port.Identifier,
                    Value = new AccessValue.Text(string.Create(context.Format.Culture, $"{directionName}, {cardinalityName}, {attached.Count} connected")),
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

    private View WireView(RoutedWire routed, Option<DataSeries> type, WireDataStyle dataStyle, Option<string> label, bool plainEndpoints, HashSet<StyleState> marks) {
        (string name, Option<StyleState> state) = dataStyle.Map<(string, Option<StyleState>)>(
            item: ("item", None), list: ("list", StyleState.Changed), tree: ("tree", StyleState.Changed),
            graft: ("graft", StyleState.Warning), flatten: ("flatten", StyleState.Good));
        HashSet<StyleState> states = state.Map(marks.TryAdd).IfNone(marks);
        (Figure.Path figure, Option<Vector2> position, string value) = routed switch {
            RoutedWire.Routed path => (Curve.Filter(_ => path.IsCubic && plainEndpoints && path.Points.Count >= 2)
                .Map(interpolation => new Figure.Path([path.Points[0], path.Points[^1]]) { Interpolation = interpolation })
                .IfNone(() => path.ToFigure()), path.LabelAt, name),
            RoutedWire.NoRoute missing => (new Figure.Path([]), Option<Vector2>.None, missing.Reason.Message),
        };
        Mark line = new(figure) {
            Key = routed.WireId,
            Style = new(StyleRole.Wire) { Series = type, States = routed is RoutedWire.NoRoute ? states.TryAdd(StyleState.Refused) : states },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Link,
                Label = label || $"{routed.From.Node.Identifier}.{routed.From.Port.Identifier} to {routed.To.Node.Identifier}.{routed.To.Port.Identifier}",
                Value = new AccessValue.Text(value),
            },
        };
        return (from text in label
                from at in position
                let tag = new Text(text) { Role = TypeRole.Note, Style = new(StyleRole.Tag) }
                select (View)new Layers(line, new Plotted(Plane, new Pinned(at, tag) { Align = UnitPoint.Center }).Grown())).IfNone(line);
    }

    private Fin<IO<Unit>> Connected(Transfer transfer, Socket target, Bound<Seq<Wire>> wires) {
        GraphSnapshot snapshot = Snapshot;
        return from lifted in Source(transfer).ToFin(Fault.Of(PresentationReason.Unfit, transfer))
               from start in snapshot.FindSocket(lifted.Socket).ToFin(Fault.Of(PresentationReason.Missing, lifted.Socket))
               from end in snapshot.FindSocket(target).ToFin(Fault.Of(PresentationReason.Missing, target))
               let attached = snapshot.ConnectedTo(lifted.Socket)
               let moved = lifted.WireId.Bind(id => attached.Find(wire => wire.Identity == id && (end.Direction.CanReceive || ActiveWire == Some(id))))
                   || (!start.Direction.CanEmit && !end.Direction.CanEmit ? attached.Filter(wire => wire.To == lifted.Socket).Last : None)
               let edit = moved.Match(
                   Some: wire => end.Direction.CanReceive
                       ? new GraphEdit.Reconnect(wire.Identity, To: target)
                       : new GraphEdit.Reconnect(wire.Identity, From: target),
                   None: () => start.Direction.CanEmit && end.Direction.CanReceive ? Connect(lifted.Socket, target) : Connect(target, lifted.Socket))
               from next in EffectivePolicy.Apply(snapshot, snapshot.Revision, edit)
               select wires.Write(EditPhase.Commit, next.Wires);

        GraphEdit Connect(Socket source, Socket destination) {
            Wire wire = new(source, destination);
            if (EffectivePolicy.Duplicates != DuplicateEdgePolicy.AllowParallel)
                return new GraphEdit.Connect(wire);

            HashSet<Key> taken = toHashSet(snapshot.Wires.Map(static held => held.Identity));
            Key endpoints = wire.Identity;
            Option<Key> id = toSeq(Enumerable.Range(0, taken.Count + 1)).Map(index => new Key.Ordinal((uint)index).Under(endpoints))
                .Find(key => !taken.Contains(key));
            return new GraphEdit.Connect(wire with { Id = id });
        }
    }

    private Fin<IO<Unit>> Detached(Transfer transfer, Bound<Seq<Wire>> wires) {
        GraphSnapshot snapshot = Snapshot;
        return from lifted in Source(transfer).ToFin(Fault.Of(PresentationReason.Unfit, transfer))
               let attached = snapshot.ConnectedTo(lifted.Socket)
               from targetWire in (lifted.WireId.Bind(id => attached.Find(wire => wire.Identity == id))
                   || ActiveWire.Bind(id => attached.Find(wire => wire.Identity == id))
                   || attached.Filter(wire => wire.To == lifted.Socket).Last).ToFin(Fault.Of(PresentationReason.Missing, lifted.Socket))
               from next in EffectivePolicy.Apply(snapshot, snapshot.Revision, new GraphEdit.Disconnect(targetWire.Identity))
               select wires.Write(EditPhase.Commit, next.Wires);
    }

    private static Option<(Socket Socket, Option<Key> WireId)> Source(Transfer transfer)
        => transfer switch {
            Transfer.Keys { Paths: [[var node, var port], ..] } => (new Socket(node, port), Option<Key>.None),
            Transfer.Keys { Paths: [[.., var node, var port, var id], ..] } => (new Socket(node, port), Some(id)),
            Transfer.Keys or Transfer.Files or Transfer.Text or Transfer.Color => None,
        };

    // --- [GEOMETRY]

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
