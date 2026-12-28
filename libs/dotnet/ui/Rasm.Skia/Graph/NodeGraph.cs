using System.Globalization;
using System.Numerics;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.Skia.Graph;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GraphLod {
    public static readonly GraphLod Minimal = new();
    public static readonly GraphLod Compact = new();
    public static readonly GraphLod Detailed = new();

    public static GraphLod FromCellPixels(float pixels)
        => pixels switch {
            < 18f => Minimal,
            < 48f => Compact,
            _ => Detailed,
        };
}

public closed record GraphFocus {
    public sealed record Node(Key NodeKey) : GraphFocus;

    public sealed record Port(Socket Socket) : GraphFocus;

    public sealed record Wire(Key WireId) : GraphFocus;

    public sealed record Group(Key FrameKey) : GraphFocus;
}

public sealed record NodeGraph(Seq<GraphNode> Nodes, Vector2 Cell, Part.Navigate Navigation) : View.Component {
    private static readonly Key s_positions = new Key.Named(nameof(Positions));
    private static readonly Key s_previewWire = new Key.Named("PreviewWire");
    private static readonly Seq<View> s_gridlines = toSeq(PhysicalAxis.Items).Bind(static along => Seq<View>(
        new Mark(new Figure.Grid(along) { Major = false }) { Style = new(StyleRole.GridFine) },
        new Mark(new Figure.Grid(along)) { Style = new(StyleRole.Grid) }));
    private static readonly Seq<StyleState> s_signals = [StyleState.Refused, StyleState.Warning, StyleState.Good];
    private static readonly Messages s_messages = Messages.Of(typeof(NodeGraph).Assembly);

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

    private GraphLayoutOptions EffectiveLayout => Curve.Map(curve => Layout with { Curve = curve }).IfNone(Layout);

    // --- [LAYOUT]

    public HashMap<Key, Vector2> Layered => GraphLayoutSolver.ComputePositions(Snapshot, Cell, Plane, Flow, EffectiveLayout, CancellationToken.None);

    public SolvedGraphLayout Solve() {
        GraphSnapshot snapshot = Snapshot;
        GraphLayoutOptions options = EffectiveLayout;
        Option<HashMap<Key, Vector2>> explicitPositions = Positions.Bind(static positions => positions.Value);
        return Session.Match(
            Some: session => session.Resolve(snapshot, Cell, Plane, Flow, explicitPositions, options, OnLayoutSolved),
            None: () => GraphLayoutSolver.Solve(snapshot, Cell, Plane, Flow, explicitPositions, options, CancellationToken.None));
    }

    public Seq<GraphFocus> TraversalOrder(SolvedGraphLayout solved) {
        GraphSnapshot snapshot = solved.Snapshot;
        Seq<Wire> wires = Focused.Map(target => target switch {
            GraphFocus.Node node => snapshot.ConnectedToNode(node.NodeKey),
            GraphFocus.Port port => snapshot.ConnectedTo(port.Socket),
            GraphFocus.Wire active => snapshot.FindWire(active.WireId).ToSeq(),
            GraphFocus.Group => snapshot.Wires,
        }).IfNone(snapshot.Wires).Filter(wire => solved.Wires.ContainsKey(wire.Identity));
        return [
            .. solved.Frames.Bind(static frame => new GraphFocus.Group(frame.Frame.Key)
                .Cons(frame.Ports.Map<GraphFocus>(static port => new GraphFocus.Port(port.Socket)))),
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
        CultureInfo culture = context.Format.Culture;
        Option<PlotPlane> overview = Plane.Proportion.Bind(ratio => solved.Bounds.Bind(rect => Plane.WithBounds(SKRect.Inflate(rect, Cell.Y, Cell.Y), ratio)));
        Part.Navigate navigation = Navigation with { Plane = Navigation.Plane with { Default = overview || Navigation.Plane.Default } };

        Option<SKRect> viewport = from across in Plane.Dimension(PhysicalAxis.Horizontal)
                                  from down in Plane.Dimension(PhysicalAxis.Vertical)
                                  let seen = new SKRect(across.Domain.From, down.Domain.From, across.Domain.To, down.Domain.To).Standardized
                                  select SKRect.Inflate(seen, float.Max(Cell.X, seen.Width * 0.25f), float.Max(Cell.Y, seen.Height * 0.25f));
        GraphLod lod = GraphLod.FromCellPixels(Plane.Dimension(PhysicalAxis.Horizontal)
            .Map(axis => context.Width * Cell.X / float.Max(1e-4f, MathF.Abs(axis.Domain.Span))).IfNone(64f));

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

        HashMap<Key, View> faces = toHashMap(toSeq(keptNodeKeys).Choose(key => solved.Nodes.Find(key)
            .Filter(static held => !held.HiddenByCollapsedGroup)
            .Map(held => (key, Faced(held, solved, lod, culture, visibleNodeKeys.Contains(key))))));
        Seq<RoutedWire> visibleWires = viewport.Match(Some: solved.VisibleWires, None: () => toSeq(solved.Wires.Values).Strict());

        return new Layers(
            new Plotted(Plane, new Pinned(Plane.Center, Dragged(solved, faces, visibleWires, culture, visibleNodeKeys, lod))) {
                Style = new(StyleRole.Well),
                Behavior = Behavior.None with { Part = navigation },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Group,
                    Label = culture.TextInfo.Listed(Seq(s_messages.Write(culture, "Graph"), Counted(culture, "Graph.Nodes", Nodes.Count), Counted(culture, "Graph.Connections", Wired.Count))),
                    Help = Focused.Map(target => {
                        (string kind, string name) = target switch {
                            GraphFocus.Node node => ("node", solved.Snapshot.FindNode(node.NodeKey).Map(static held => held.Title).IfNone(node.NodeKey.Identifier)),
                            GraphFocus.Port port => ("port", Named(solved.Snapshot, port.Socket, culture)),
                            GraphFocus.Wire wire => ("connection", solved.Snapshot.FindWire(wire.WireId)
                                .Map(held => held.Label.IfNone(() => Joined(solved.Snapshot, held.From, held.To, culture))).IfNone(wire.WireId.Identifier)),
                            GraphFocus.Group group => ("group", solved.Snapshot.FindFrame(group.FrameKey).Map(static held => held.Title).IfNone(group.FrameKey.Identifier)),
                        };
                        return s_messages.Write(culture, "Graph.Focused", ("kind", kind), ("name", name));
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
                    Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = s_messages.Write(culture, "Graph.Overview") },
                }.Stretched(PhysicalAxis.Horizontal)) : [])).Grown()).Grown();
    }

    private View Dragged(SolvedGraphLayout solved, HashMap<Key, View> faces, Seq<RoutedWire> visibleWires, CultureInfo culture, HashSet<Key> visible, GraphLod lod) {
        bool positiveUp = Plane.Dimension(PhysicalAxis.Vertical).Exists(static axis => axis.Domain.Span > 0f);
        Seq<View> frameViews = solved.Frames.Choose(held => Figure.Region.Spanning(held.Box.Left, held.Box.Right, held.Box.Top, held.Box.Bottom).Map(region => {
            float top = positiveUp ? held.Box.Bottom : held.Box.Top;
            Seq<View> parts = [
                new Mark(region) { Style = new(StyleRole.Group) { States = Focused == Some<GraphFocus>(new GraphFocus.Group(held.Frame.Key)) ? [StyleState.Highlighted] : [] } },
                new Mark(new Figure.Label(new Figure.Path([new Vector2(held.Box.Left, top), new Vector2(held.Box.Right, top)]), [held.Frame.Title])) {
                    Style = new(StyleRole.Group),
                },
            ];
            return (View)new Layers(parts) {
                Key = held.Frame.Key,
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Group,
                    Label = held.Frame.Title,
                    Expanded = !held.Collapsed,
                    Value = new AccessValue.Text(Counted(culture, "Graph.Nodes", held.Members.Count)),
                },
            };
        })).Strict();

        HashMap<Key, int> cycles = Policy.Acyclic && !solved.Snapshot.IsAcyclic
            ? toHashMap(solved.Snapshot.Components.Cyclic.Map(static (members, index) => members.Map(member => (member, index))).Flatten()) : [];
        Seq<View> wireViews = visibleWires.Choose(routed => solved.Snapshot.FindWire(routed.WireId).Map(wire => {
            bool highlighted = Selected.Holds(wire.From.Node) || Selected.Holds(wire.To.Node)
                || ActiveWire == Some(routed.WireId) || Focused == Some<GraphFocus>(new GraphFocus.Wire(routed.WireId))
                || Hovering.Exists(socket => socket == wire.From || socket == wire.To);
            Option<DataSeries> type = (solved.Ports.Find(wire.From) || solved.Ports.Find(wire.To)).Map(static port => port.Port.Type);
            HashSet<StyleState> marks = cycles.Find(wire.From.Node).Exists(cycle => cycles.Find(wire.To.Node) == Some(cycle)) ? [StyleState.Warning] : [];
            return WireView(solved.Snapshot, culture, routed, type, wire.DataStyle, wire.Label, highlighted ? marks.TryAdd(StyleState.Highlighted) : marks);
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
        Seq<View> ports = solved.Frames.Filter(static frame => !frame.Ports.IsEmpty).Map(frame => Ported(frame.Frame.Key, frame.Ports, solved, culture))
            + (lod == GraphLod.Minimal ? [] : solved.Shown.Filter(node => visible.Contains(node.Node.Key) && !node.Ports.IsEmpty)
                .Map(node => Ported(node.Node.Key, node.Ports, solved, culture)));
        return new Layers([layer.Grown(), .. ports]) {
            Behavior = Behavior.None with { Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) => Detached(transfer, wires))) },
        }.Grown();
    }

    // --- [FACES]

    private View Faced(PlacedGraphNode held, SolvedGraphLayout solved, GraphLod lod, CultureInfo culture, bool visible) {
        GraphNode node = held.Node;
        HashSet<StyleState> states = Selected.Holds(node.Key) ? node.States.TryAdd(StyleState.Chosen) : node.States;
        bool focused = Focused == Some<GraphFocus>(new GraphFocus.Node(node.Key));
        View content = !visible ? new Layers() : lod == GraphLod.Minimal || node.Collapsed ? Header(node) : NodeBody();
        return content with {
            Style = new(StyleRole.Card) { States = focused ? states.TryAdd(StyleState.Highlighted) : states },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Group,
                Label = node.Title,
                Expanded = !node.Collapsed,
                Value = new AccessValue.Text(culture.TextInfo.Listed(Seq(Counted(culture, "Graph.Inputs", node.Inputs.Count),
                    Counted(culture, "Graph.Outputs", node.Outputs.Count), Counted(culture, "Graph.Connections", solved.Snapshot.Degree(node.Key))))),
            },
        };

        View NodeBody() {
            View body = (node.Body.Map(build => build(lod)) || (lod == GraphLod.Detailed ? node.Face : None))
                .IfNone(() => lod == GraphLod.Detailed ? Labeled(node, Fraction.Clamped(1f / node.Rows(Flow))) : Header(node));
            return new Fitted(body, Header(node), new Layers()) { Along = PhysicalAxis.Vertical };
        }
    }

    private Flex Labeled(GraphNode node, Fraction share) {
        (Seq<Port> leading, Seq<Port> trailing) = EffectiveLayout.Reverses(Flow) ? (node.Outputs, node.Inputs) : (node.Inputs, node.Outputs);
        return new(PhysicalAxis.Vertical, Seq<View>(Header(node) with { BoxSizing = BoxSizing.Content with { Height = new Sizing.Share(share) } })
            + toSeq(Enumerable.Range(0, node.Rows(Flow) - 1)).Map(index => (View)new Flex(
                PhysicalAxis.Horizontal,
                Labeled(leading.At(index), TextAlignment.Left),
                Labeled(trailing.At(index), TextAlignment.Right)) {
                Style = new(StyleRole.ListRow),
                BoxSizing = BoxSizing.Content with { Height = new Sizing.Share(share) },
            }));
    }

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

    private View Ported(Key owner, Seq<PortAnchor> owned, SolvedGraphLayout solved, CultureInfo culture)
        => new Plotted(Plane, owned.Map(slot => {
            Key handleKey = slot.CollapsedFrame.IsSome ? Editing.Key.Composed(slot.Socket.Node, slot.Socket.Port) : slot.Socket.Port;
            bool isHighlighted = Hovering == Some(slot.Socket) || Focused == Some<GraphFocus>(new GraphFocus.Port(slot.Socket));
            Seq<Wire> attached = solved.Snapshot.ConnectedTo(slot.Socket);
            Option<Wire> active = ActiveWire.Bind(id => attached.Find(wire => wire.Identity == id));
            Option<Wire> liftWire = slot.Direction.CanEmit ? active : active || attached.Last;
            Option<Key> lifted = liftWire.Map(static wire => wire.Identity);
            MessageValue limit = slot.Port.Cardinality switch {
                PortCardinality.Single => 1,
                PortCardinality.Unlimited => "none",
                PortCardinality.Bounded bounded => bounded.Max,
            };
            return new Pinned(slot.Anchor, new Layers {
                Key = handleKey,
                Style = new(StyleRole.Port) { Series = slot.Port.Type, States = isHighlighted ? [StyleState.Highlighted] : [] },
                Behavior = Behavior.None with {
                    Part = new Part.Choose([handleKey], Pressing(handleKey, slot.Socket)) {
                        Hovered = Hovered.Map<Func<Option<Key>, IO<Unit>>>(hovered => over => hovered.Write(EditPhase.Preview, over.Map(_ => slot.Socket))),
                    },
                    Lift = Wires.Filter(static wires => wires.Settable).Map(_ => Lift.Of(_ => new Transfer.Keys([
                        Seq(slot.Socket.Node, slot.Socket.Port) + lifted.ToSeq(),
                    ])) with {
                        Preview = Some<Func<Vector2, View>>(pointer => Preview(solved, culture, slot, lifted, pointer)),
                    }),
                    Drop = Wires.Filter(static wires => wires.Settable).Map(wires => new Drop((transfer, _, _) => Connected(transfer, slot.Socket, wires))),
                },
                Spoken = Accessible.Derived with {
                    Role = AccessRole.Handle,
                    Label = slot.Port.Name || slot.Socket.Port.Identifier,
                    Value = new AccessValue.Text(s_messages.Write(culture, "Graph.Port",
                        ("direction", slot.Direction.Map(input: "input", output: "output", bidirectional: "other")), ("limit", limit), ("count", attached.Count))),
                },
            }) { Align = UnitPoint.Center };
        })) { Key = owner.Under(new Key.Named(nameof(Port))) }.Grown();

    private Bound<Selection> Pressing(Key handleKey, Socket socket)
        => new(handleKey, socket.Port.Identifier, Some<Selection>(new Selection.One(None)),
            edit => Chosen.Filter(static chosen => chosen.Settable).Map(chosen => chosen.Write(edit.Phase, Selected.Navigated(Nodes.Map(static node => node.Key), socket.Node, extend: false)))
                .IfNone(unitIO)
                .Bind(_ => Focus.Filter(static focus => focus.Settable).Map(focus => focus.Write(edit.Phase, Some<GraphFocus>(new GraphFocus.Port(socket)))).IfNone(unitIO))) {
            Settable = Chosen.Exists(static chosen => chosen.Settable) || Focus.Exists(static focus => focus.Settable),
        };

    // --- [WIRES]

    private View Preview(SolvedGraphLayout solved, CultureInfo culture, PortAnchor slot, Option<Key> lifted, Vector2 pointer) {
        GraphLayoutOptions options = EffectiveLayout;
        (float clearance, float width) = options.WireSize(Cell);
        Option<Socket> snapped = solved.HitPort(pointer, float.Max(clearance, width)).Filter(target => target != slot.Socket || Policy.AllowSelfLinks);
        GraphSnapshot snapshot = solved.Snapshot;
        Option<RoutedWire> planned = from target in snapped
                                     from edit in Connection(snapshot, slot.Socket, lifted, target).ToOption()
                                     from next in Policy.Preflight(snapshot, edit).ToOption()
                                     from wire in next.Wires.Last
                                     from start in solved.Ports.Find(wire.From)
                                     from end in solved.Ports.Find(wire.To)
                                     select GraphRouter.RouteOne(wire with { Id = s_previewWire }, start, end, solved.ObstacleIndex,
                                         options.Routing, clearance, width, options.Curve, CancellationToken.None);
        Socket source = lifted.Bind(snapshot.FindWire).Map(static wire => wire.From).IfNone(slot.Socket);
        RoutedWire routed = planned.IfNone(() => solved.RoutePreview(s_previewWire, source, pointer, snapped,
            options.Routing, clearance, width, options.Curve, CancellationToken.None));
        return WireView(snapshot, culture, routed, slot.Port.Type, slot.Port.DataStyle, None,
            snapped.IsSome && planned.IsNone ? [StyleState.Refused] : [StyleState.Highlighted]);
    }

    private View WireView(GraphSnapshot snapshot, CultureInfo culture, RoutedWire routed, Option<DataSeries> type, WireDataStyle dataStyle, Option<string> label, HashSet<StyleState> marks) {
        (string style, Option<StyleState> state) = dataStyle.Map<(string, Option<StyleState>)>(
            item: ("other", None), list: ("list", StyleState.Changed), tree: ("tree", StyleState.Changed),
            graft: ("graft", StyleState.Warning), flatten: ("flatten", StyleState.Good));
        HashSet<StyleState> states = state.Map(marks.TryAdd).IfNone(marks);
        (Figure.Path figure, Option<Vector2> position, string value) = routed switch {
            RoutedWire.Routed path => (path.ToFigure(), path.LabelAt, s_messages.Write(culture, "Graph.DataStyle", ("style", style))),
            RoutedWire.NoRoute missing => (new Figure.Path([]), Option<Vector2>.None, missing.Reason.Message),
        };
        Mark line = new(figure) {
            Key = routed.WireId,
            Style = new(StyleRole.Wire) { Series = type, States = routed is RoutedWire.NoRoute ? states.TryAdd(StyleState.Refused) : states },
            Spoken = Accessible.Derived with {
                Role = AccessRole.Link,
                Label = label.IfNone(() => Joined(snapshot, routed.From, routed.To, culture)),
                Value = new AccessValue.Text(value),
            },
        };
        return (from text in label
                from at in position
                let tag = new Text(text) { Role = TypeRole.Note, Style = new(StyleRole.Tag) }
                select (View)new Layers(line, new Plotted(Plane, new Pinned(at, tag) { Align = UnitPoint.Center }).Grown())).IfNone(line);
    }

    // --- [SPEECH]

    private static string Counted(CultureInfo culture, string message, int count) => s_messages.Write(culture, message, ("count", count));

    private static string Named(GraphSnapshot snapshot, Socket socket, CultureInfo culture)
        => culture.TextInfo.Listed(snapshot.FindSocket(socket).Map(static held => Seq(held.Node.Title, held.Port.Name.IfNone(held.Port.Key.Identifier)))
            .IfNone(() => Seq(socket.Node.Identifier, socket.Port.Identifier)));

    private static string Joined(GraphSnapshot snapshot, Socket from, Socket to, CultureInfo culture)
        => s_messages.Write(culture, "Graph.Connection", ("from", Named(snapshot, from, culture)), ("to", Named(snapshot, to, culture)));

    // --- [EDITS]

    private Fin<IO<Unit>> Connected(Transfer transfer, Socket target, Bound<Seq<Wire>> wires) {
        GraphSnapshot snapshot = Snapshot;
        return from lifted in Source(transfer).ToFin(Fault.Of(SkiaReason.Unfit, transfer))
               from edit in Connection(snapshot, lifted.Socket, lifted.WireId, target)
               from change in WireEdit(wires, snapshot, edit)
               select change;
    }

    private Fin<GraphEdit> Connection(GraphSnapshot snapshot, Socket source, Option<Key> wireId, Socket target)
        => from start in snapshot.FindSocket(source).ToFin(Fault.Of(SkiaReason.Missing, source))
           from end in snapshot.FindSocket(target).ToFin(Fault.Of(SkiaReason.Missing, target))
           let attached = snapshot.ConnectedTo(source)
           let moved = wireId.Bind(id => attached.Find(wire => wire.Identity == id && (end.Direction.CanReceive || ActiveWire == Some(id))))
               || (!start.Direction.CanEmit && !end.Direction.CanEmit ? attached.Filter(wire => wire.To == source).Last : None)
           select moved.Match<GraphEdit>(
                   Some: wire => end.Direction.CanReceive
                       ? new GraphEdit.Reconnect(wire.Identity, To: target)
                       : new GraphEdit.Reconnect(wire.Identity, From: target),
                   None: () => new GraphEdit.Connect(start.Direction.CanEmit && end.Direction.CanReceive
                       ? new Wire(source, target) : new Wire(target, source)));

    private Fin<IO<Unit>> Detached(Transfer transfer, Bound<Seq<Wire>> wires) {
        GraphSnapshot snapshot = Snapshot;
        return from lifted in Source(transfer).ToFin(Fault.Of(SkiaReason.Unfit, transfer))
               let attached = snapshot.ConnectedTo(lifted.Socket)
               from targetWire in (lifted.WireId.Bind(id => attached.Find(wire => wire.Identity == id))
                   || ActiveWire.Bind(id => attached.Find(wire => wire.Identity == id))
                   || attached.Filter(wire => wire.To == lifted.Socket).Last).ToFin(Fault.Of(SkiaReason.Missing, lifted.Socket))
               from change in WireEdit(wires, snapshot, new GraphEdit.Disconnect(targetWire.Identity))
               select change;
    }

    private Fin<IO<Unit>> WireEdit(Bound<Seq<Wire>> wires, GraphSnapshot snapshot, GraphEdit edit)
        => Policy.Preflight(snapshot, edit).Map(_ => wires.Edited(new Edit<Seq<Wire>>(EditPhase.Commit,
            current => Policy.Preflight(snapshot with { Wires = current }, edit).Map(static next => next.Wires))));

    private static Option<(Socket Socket, Option<Key> WireId)> Source(Transfer transfer)
        => transfer switch {
            Transfer.Keys { Paths: [[var node, var port], ..] } => (new Socket(node, port), Option<Key>.None),
            Transfer.Keys { Paths: [[var node, var port, var id], ..] } => (new Socket(node, port), Some(id)),
            Transfer.Keys or Transfer.Files or Transfer.Text or Transfer.Color => None,
        };
}
