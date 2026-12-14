using System.Numerics;
using GraphShape.Algorithms.Layout;
using QuikGraph;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Port(Key Key, DataSeries Type) {
    public Option<string> Label { get; init; }
    public bool Many { get; init; }
}

public sealed record Socket(Key Node, Key Port);

public sealed record Wire(Socket From, Socket To);

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Group {
    private Group(Key key, string title) => (Key, Title) = (key, title);

    public Key Key { get; init; }
    public string Title { get; init; }

    internal abstract Option<SKRect> Framed(HashMap<Key, SKRect> boxes, float margin);

    internal static Option<SKRect> Enclosing(Seq<SKRect> boxes, float margin) => boxes.Head.Map(first => SKRect.Inflate(boxes.Tail.Fold(first, SKRect.Union), margin, margin));

    public sealed record Members(Key Key, string Title, Seq<Key> Nodes) : Group(Key, Title) {
        internal override Option<SKRect> Framed(HashMap<Key, SKRect> boxes, float margin) => Enclosing(Nodes.Choose(boxes.Find), margin);
    }

    public sealed record Bounds(Key Key, string Title, SKRect Frame) : Group(Key, Title) {
        internal override Option<SKRect> Framed(HashMap<Key, SKRect> boxes, float margin) => Some(Frame.Standardized);
    }
}

public sealed record Graph<TNode>(Seq<TNode> Nodes, Func<TNode, Key> Key, Func<TNode, string> Title, Vector2 Row, PlotPlane View, Part.Viewport Navigation)
    where TNode : notnull {

    // --- [STATE]

    private static readonly Seq<View> s_gridlines = toSeq(PhysicalAxis.Items).Bind(static along => Seq<View>(
        new View.Mark(new Figure.Grid(along) { Major = false }) { Role = StyleRole.GridFine },
        new View.Mark(new Figure.Grid(along)) { Role = StyleRole.Grid }));

    public HashMap<Key, Vector2> Positions { get; init; }
    public Func<TNode, Seq<Port>> Inputs { get; init; } = static _ => [];
    public Func<TNode, Seq<Port>> Outputs { get; init; } = static _ => [];
    public Option<Func<TNode, View>> Face { get; init; }
    public Option<Func<TNode, GlyphSource>> Glyph { get; init; }
    public Func<TNode, HashSet<StyleState>> States { get; init; } = static _ => [];
    public Seq<Wire> Wires { get; init; }
    public Seq<Group> Groups { get; init; }
    public PhysicalAxis Flow { get; init; } = PhysicalAxis.Horizontal;
    public Selection Selection { get; init; } = Selection.Unselected;
    public Option<Func<Edit<Selection>, IO<Unit>>> Selected { get; init; }
    public Option<Socket> Hovered { get; init; }
    public Option<Func<Option<Socket>, IO<Unit>>> Hover { get; init; }
    public Option<Func<Edit<HashMap<Key, Vector2>>, IO<Unit>>> Moved { get; init; }
    public Option<Func<Edit<Seq<Wire>>, IO<Unit>>> Wired { get; init; }
    public Func<Port, Port, bool> Accepts { get; init; } = static (output, input) => output.Type.Ordinal == input.Type.Ordinal;
    public Option<Marquee> Marquee { get; init; }
    public bool Snaps { get; init; }
    public bool Minimap { get; init; }
    public Option<Interpolation> Curve { get; init; }
    public StyleRole Role { get; init; } = StyleRole.Well;

    private Seq<Node> Noded => Nodes.Map(node => new Node(node, Key(node), Title(node), Inputs(node), Outputs(node))).Strict();

    // --- [LAYOUT]

    public HashMap<Key, Vector2> Layered => Laid(Noded);

    private HashMap<Key, Vector2> Laid(Seq<Node> nodes) {
        HashMap<Key, Vector2> sizes = toHashMap(nodes.Map(node => (node.Key, Size(node))));
        ILookup<Key, Key> targets = Wires.Map(static wire => (From: wire.From.Node, To: wire.To.Node)).Filter(edge => edge.From != edge.To && sizes.ContainsKey(edge.From) && sizes.ContainsKey(edge.To)).Distinct()
            .ToLookup(static edge => edge.From, static edge => edge.To);
        SugiyamaLayoutAlgorithm<Key, SEquatableEdge<Key>, BidirectionalGraph<Key, SEquatableEdge<Key>>> layout = new(
            nodes.Map(static node => node.Key).ToBidirectionalGraph(key => targets[key].Select(target => new SEquatableEdge<Key>(key, target)), allowParallelEdges: false),
            nodes.ToDictionary(static node => node.Key, node => new GraphShape.Size(Size(node).X, Size(node).Y)),
            new SugiyamaLayoutParameters { Direction = Flow.Map(horizontal: LayoutDirection.LeftToRight, vertical: LayoutDirection.TopToBottom), LayerGap = Flow.Of(Row), SliceGap = Row.Y }) {
            Rand = new Random(0),
        };
        layout.Compute();
        return toHashMap(from held in toSeq(layout.VerticesPositions)
                         let size = sizes[held.Key]
                         let corner = new Vector2((float)held.Value.X, (float)held.Value.Y) - size / 2f
                         select (held.Key, new Vector2(Directed(PhysicalAxis.Horizontal, corner.X, size.X), Directed(PhysicalAxis.Vertical, corner.Y, size.Y))));
    }

    // --- [DRAWING]

    public View Drawn {
        get {
            Seq<Node> nodes = Noded;
            Seq<Key> keys = nodes.Map(static node => node.Key).Strict();
            HashMap<Key, Vector2> positions = keys.ForAll(Positions.ContainsKey) ? Positions : Laid(nodes).AddOrUpdateRange(Positions.AsIterable());
            Option<SKRect> near = from across in View.Dimension(PhysicalAxis.Horizontal)
                                  from down in View.Dimension(PhysicalAxis.Vertical)
                                  let seen = new SKRect(across.Domain.From, down.Domain.From, across.Domain.To, down.Domain.To).Standardized
                                  select SKRect.Inflate(seen, seen.Width, seen.Height);
            Seq<(Node Node, SKRect Box, Seq<Slot> Slots)> placed = (from node in nodes
                                                                    let box = SKRect.Create(positions[node.Key], new SKSize(Size(node)))
                                                                    select (Node: node, Box: box, Slots: Slots(node, box).Strict())).Strict();
            Links links = new(toHashMap(placed.Bind(static held => held.Slots).Map(static slot => (slot.Socket, slot))), Wires.ToLookup(static wire => wire.To));
            HashMap<Key, View.Pin> faces = toHashMap(from held in placed
                                                     let ports = held.Slots.Map(slot => (View)Ported(slot, links, keys)).Strict()
                                                     select (held.Node.Key, Faced(held.Node, held.Box, near.ForAll(held.Box.IntersectsWithInclusive) ? Detailed(held.Node, ports) : new View.Overlay(new View.Box(), ports))));
            HashMap<Key, SKRect> boxes = toHashMap(placed.Map(static held => (held.Node.Key, held.Box)));
            Seq<(Group Group, SKRect Box)> groups = Groups.Choose(group => group.Framed(boxes, Row.Y).Map(box => (group, box))).Strict();
            Part.Viewport navigation = Navigation with {
                Rest = (from content in Group.Enclosing(placed.Map(static held => held.Box) + groups.Map(static held => held.Box), Row.Y)
                        from ratio in View.Proportion.Map(static held => (float)held)
                        let width = float.Max(content.Width, content.Height * ratio)
                        from across in Centered(View, PhysicalAxis.Horizontal, content.MidX, width)
                        from plane in Centered(across, PhysicalAxis.Vertical, content.MidY, width / ratio)
                        select plane).IfNone(Navigation.Rest),
            };
            Points<HashMap<Key, Vector2>> points = new(held => keys.Choose(key => held.Find(key).Map(at => new HandlePoint(key, at))),
                (held, targets, _) => (Moved.IsSome ? targets.Fold(held, static (moved, target) => moved.AddOrUpdate(target.Key, target.At)) : held, []));
            View canvas = new View.Plot(View, [
                new Handles<HashMap<Key, Vector2>>(positions, points, Moved.IfNone(static _ => unitIO)) {
                    Selection = Selection,
                    Selected = Selected,
                    Marquee = Marquee,
                    Snaps = Snaps,
                    Handle = (key, at) => faces[key] with { At = at },
                }.Drawn(View, s_gridlines + groups.Map<View>(static group => new View.Pin(new Vector2(group.Box.Left, group.Box.Top),
                    new View.Flex(PhysicalAxis.Vertical, [new View.Text([group.Group.Title]) { Role = StyleRole.Caption, MaxLines = 1 }]) {
                        Role = StyleRole.Group,
                        Accessible = new Accessible { Role = AccessRole.Group, Label = group.Group.Title },
                    }) {
                    Key = group.Group.Key,
                    Span = new Vector2(group.Box.Width, group.Box.Height),
                }) + Wires.Choose(wire => from start in links.Slots.Find(wire.From).Filter(static slot => slot.Output)
                                          from end in links.Slots.Find(wire.To)
                                          select (View)Line(start.Anchor, end.Anchor, start.Port.Type,
                                              Selection.Holds(wire.From.Node) || Selection.Holds(wire.To.Node) || Hovered.Exists(socket => socket == wire.From || socket == wire.To) ? [StyleState.Highlighted] : []))) with {
                    Drop = Wired.Map(wired => new Drop((transfer, _, _) => Detached(transfer, links, wired))),
                },
            ]) {
                Role = Role,
                Part = navigation,
                Accessible = new Accessible { Role = AccessRole.Group },
            }.Grown;
            Seq<View> minimap = Minimap
                ? [new View.Flex(PhysicalAxis.Horizontal, [
                    navigation.Overview(View, placed.Choose(held => Figure.Region.Spanning(held.Box.Left, held.Box.Right, held.Box.Top, held.Box.Bottom)
                        .Map(region => (View)new View.Mark(region) { Role = StyleRole.Card, States = Selection.Holds(held.Node.Key) ? [StyleState.Selected] : [] }))),
                ]) {
                    Role = StyleRole.Hud,
                    Accessible = new Accessible { Role = AccessRole.Group },
                    Align = new UnitPoint(Fraction.MaxValue, Fraction.MaxValue),
                }]
                : [];
            return new View.Overlay(canvas, Seq(navigation.Zooms(View) with { Align = new UnitPoint(Fraction.MaxValue, Fraction.MinValue) }) + minimap).Grown;
        }
    }

    // --- [FACES]

    private View.Pin Faced(Node node, SKRect box, View content) {
        HashSet<StyleState> marks = States(node.Item);
        return new View.Pin(box.Location, content) {
            Span = Size(node),
            Role = StyleRole.Card,
            States = Selection.Holds(node.Key) ? marks.TryAdd(StyleState.Selected) : marks,
            Accessible = new Accessible { Label = node.Title },
        };
    }

    private View.Choice Detailed(Node node, Seq<View> ports) {
        HashSet<StyleState> marks = States(node.Item);
        return new View.Choice(PhysicalAxis.Vertical, [
            new View.Overlay(Face.Map(face => face(node.Item)).IfNone(() => Labeled(node, marks, new Sizing.Percent(new Fraction(1f / Rows(node))))), ports),
            new View.Overlay(new View.Flex(PhysicalAxis.Vertical, [Header(node, marks) with { Height = Sizing.Grow.Unit }]), ports),
            new View.Box()]);
    }

    private View.Flex Labeled(Node node, HashSet<StyleState> marks, Sizing share)
        => new(PhysicalAxis.Vertical, Seq<View>(Header(node, marks) with { Height = share }) + toSeq(Range(0, Rows(node) - 1)).Map(index => (View)new View.Flex(PhysicalAxis.Horizontal, [
                PortLabel(node.Inputs.At(index), TextAlignment.Left),
                PortLabel(node.Outputs.At(index), TextAlignment.Right),
            ]) {
            Role = StyleRole.ListRow,
            Height = share,
        }));

    private View.Flex Header(Node node, HashSet<StyleState> marks)
        => Panel.Header(Panel.Icon(Glyph.Map(glyph => glyph(node.Item))), node.Title, None, Panel.StatusGlyph(marks).ToSeq());

    private static View PortLabel(Option<Port> port, TextAlignment alignment)
        => port.Bind(static held => held.Label)
            .Map(label => (View)new View.Text([label]) { MaxLines = 1, Alignment = alignment, Width = Sizing.Grow.Unit })
            .IfNone(static () => new View.Box { Width = Sizing.Grow.Unit });

    private View.Pin Ported(Slot slot, Links links, Seq<Key> keys)
        => new(slot.Unit, new Part.Choice([slot.Socket.Port], new Selection.One(None), edit => Selected.Map(selected => selected(edit.Map(_ => Selection.Navigated(keys, slot.Socket.Node, extend: false)).As())).IfNone(unitIO)) {
            Hover = Hover.Map(report => (Func<Option<Key>, IO<Unit>>)(hovered => report(hovered.Map(_ => slot.Socket)))),
        }.Drawn(
            _ => new View.Box {
                Role = StyleRole.Port,
                Series = slot.Port.Type,
                States = Hovered == Some(slot.Socket) ? [StyleState.Highlighted] : [],
                Accessible = new Accessible { Label = slot.Port.Label },
            },
            members => new View.Flex(PhysicalAxis.Horizontal, members) {
                Key = slot.Socket.Node,
                Lift = Wired.Map(_ => Lift.Of(ports => new Transfer.Keys(ports.Map(port => Seq(slot.Socket.Node, port)))) with {
                    Preview = links.Slots.Find(links.Attached(slot.Socket).Head.Map(static wire => wire.From).IfNone(slot.Socket))
                        .Map(start => (Func<Vector2, View>)(pointer => Line(start.Anchor, pointer, slot.Port.Type, []))),
                }),
                Drop = Wired.Map(wired => new Drop((transfer, _, _) =>
                    from source in Source(transfer)
                    from wires in Rewired(source, slot.Socket, links)
                    select wired(Edit.Of(EditPhase.Commit, wires)))),
            })) {
            Align = UnitPoint.Center,
        };

    // --- [WIRES]

    private View.Mark Line(Vector2 start, Vector2 end, DataSeries type, HashSet<StyleState> marks)
        => new(new Figure.Path([start, end]) { Interpolation = Curve.IfNone(() => Flow.Map(horizontal: Interpolation.BumpX, vertical: Interpolation.BumpY)) }) {
            Role = StyleRole.Wire,
            Series = type,
            States = marks,
        };

    private Option<Seq<Wire>> Rewired(Socket source, Socket target, Links links) {
        Seq<Wire> attached = links.Attached(source);
        return from wire in attached.Head.Filter(_ => links.Slots.Find(target).Exists(static slot => !slot.Output)).Map(held => new Wire(held.From, target))
                   || Some(links.Slots.Find(source).Exists(static slot => slot.Output) ? new Wire(source, target) : new Wire(target, source))
               from output in links.Slots.Find(wire.From).Filter(static slot => slot.Output)
               from input in links.Slots.Find(wire.To).Filter(static slot => !slot.Output)
               where Accepts(output.Port, input.Port) && !Wires.Exists(held => held == wire)
               select Wires.Filter(held => !attached.Exists(moved => moved == held) && (input.Port.Many || held.To != wire.To)).Add(wire);
    }

    private Option<IO<Unit>> Detached(Transfer transfer, Links links, Func<Edit<Seq<Wire>>, IO<Unit>> wired)
        => from source in Source(transfer)
           let attached = links.Attached(source)
           where !attached.IsEmpty
           select wired(Edit.Of(EditPhase.Commit, Wires.Filter(wire => !attached.Exists(held => held == wire))));

    private static Option<Socket> Source(Transfer transfer)
        => from keys in Optional(transfer as Transfer.Keys)
           from path in keys.Paths.Head
           from node in path.Init.Last
           from port in path.Last
           select new Socket(node, port);

    // --- [GEOMETRY]

    private Seq<Slot> Slots(Node node, SKRect box)
        => from side in Seq((Ports: node.Inputs, Output: false), (Ports: node.Outputs, Output: true))
           from held in side.Ports.Map(static (port, index) => (Port: port, Index: index))
           let at = Flow.Cross.With(Flow.With(Vector2.Zero, side.Output ? 1f : 0f), Flow == PhysicalAxis.Horizontal ? (held.Index + 1.5f) / Rows(node) : (held.Index + 0.5f) / side.Ports.Count)
           select new Slot(new Socket(node.Key, held.Port.Key), held.Port, side.Output, at,
               new Vector2(Along(PhysicalAxis.Horizontal, box.Left, box.Right, at.X), Along(PhysicalAxis.Vertical, box.Top, box.Bottom, 1f - at.Y)));

    private int Rows(Node node) => Flow == PhysicalAxis.Horizontal ? 1 + int.Max(node.Inputs.Count, node.Outputs.Count) : 1;

    private Vector2 Size(Node node) => Row with { Y = Row.Y * Rows(node) };

    private static Option<PlotPlane> Centered(PlotPlane plane, PhysicalAxis along, float middle, float span)
        => from axis in plane.Dimension(along)
           let half = MathF.CopySign(span, axis.Domain.Span) / 2f
           from domain in AxisRange.Validated(middle - half, middle + half).ToOption()
           from centered in plane.WithDomain(along, domain)
           select centered;

    private float Along(PhysicalAxis along, float low, float high, float fraction) => Rising(along) ? float.Lerp(low, high, fraction) : float.Lerp(high, low, fraction);

    private float Directed(PhysicalAxis along, float start, float extent) => Rising(along) == (along == PhysicalAxis.Horizontal) ? start : -(start + extent);

    private bool Rising(PhysicalAxis along) => View.Dimension(along).Exists(static axis => axis.Domain.Span > 0f);

    private sealed record Node(TNode Item, Key Key, string Title, Seq<Port> Inputs, Seq<Port> Outputs);

    private sealed record Slot(Socket Socket, Port Port, bool Output, Vector2 Unit, Vector2 Anchor);

    private sealed record Links(HashMap<Socket, Slot> Slots, ILookup<Socket, Wire> Incoming) {
        internal Seq<Wire> Attached(Socket socket) => Slots.Find(socket).Exists(static slot => !slot.Output) ? toSeq(Incoming[socket]) : [];
    }
}
