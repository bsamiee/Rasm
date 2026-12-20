using System.Numerics;
using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Graph;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Port(Key Key, DataSeries Type) {
    public Option<string> Name { get; init; }
    public Option<PortDirection> Direction { get; init; }
    public PortCardinality Cardinality { get; init; } = new PortCardinality.Single();
    public PortSide Side { get; init; } = PortSide.Auto;
    public WireDataStyle DataStyle { get; init; } = WireDataStyle.Item;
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

    public Key Identity => Id.IfNone(() => Key.Composed(From.Node, From.Port, To.Node, To.Port));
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
        => from side in Seq((Ports: Inputs, Direction: PortDirection.Input), (Ports: Outputs, Direction: PortDirection.Output))
           from slot in side.Ports.Map(static (port, index) => (Port: port, Index: index))
           select (slot.Port, slot.Port.Direction.IfNone(side.Direction), side.Direction.CanEmit, slot.Index, side.Ports.Count);

    internal int Rows(PhysicalAxis flow) => !Collapsed && flow == PhysicalAxis.Horizontal ? 1 + int.Max(Inputs.Count, Outputs.Count) : 1;

    internal Vector2 Measure(Vector2 cell, PhysicalAxis flow)
        => Collapsed ? cell : Size.Filter(static size => Figure.Placeable(size) && size.X > 0f && size.Y > 0f)
            .IfNone(() => cell with { Y = cell.Y * Rows(flow) });
}

[SmartEnum]
public sealed partial class PortDirection {
    public static readonly PortDirection Input = new(canReceive: true, canEmit: false);
    public static readonly PortDirection Output = new(canReceive: false, canEmit: true);
    public static readonly PortDirection Bidirectional = new(canReceive: true, canEmit: true);

    public bool CanReceive { get; }
    public bool CanEmit { get; }
}

public closed record PortCardinality {
    public bool Allows(int existingCount)
        => this switch {
            Single => existingCount is < 1,
            Unlimited => true,
            Bounded bounded => existingCount < bounded.Max,
        };

    public static Fin<PortCardinality> AtMost(int max)
        => Fault.Unless(max >= 1, SkiaReason.Range, max).Map<PortCardinality>(_ => new Bounded(max));

    public sealed record Single : PortCardinality;

    public sealed record Unlimited : PortCardinality;

    public sealed record Bounded : PortCardinality {
        internal Bounded(int max) => Max = max;

        public int Max { get; }
    }
}

[SmartEnum]
public sealed partial class PortSide {
    public static readonly PortSide Auto = new();
    public static readonly PortSide Leading = new();
    public static readonly PortSide Trailing = new();
    public static readonly PortSide Top = new();
    public static readonly PortSide Bottom = new();

    public Vector2 OutwardTangent(PhysicalAxis flow, bool output)
        => Map(auto: flow.With(Vector2.Zero, output ? 1f : -1f),
            leading: -Vector2.UnitX, trailing: Vector2.UnitX, top: -Vector2.UnitY, bottom: Vector2.UnitY);
}

[SmartEnum]
public sealed partial class WireDataStyle {
    public static readonly WireDataStyle Item = new();
    public static readonly WireDataStyle List = new();
    public static readonly WireDataStyle Tree = new();
    public static readonly WireDataStyle Graft = new();
    public static readonly WireDataStyle Flatten = new();
}

public sealed record GraphSnapshot(long Revision, Seq<GraphNode> Nodes, Seq<Wire> Wires, Seq<NodeFrame> Frames) {
    public Option<GraphNode> FindNode(Key key) => Nodes.Find(node => node.Key == key);

    public Option<(GraphNode Node, Port Port, PortDirection Direction)> FindSocket(Socket socket)
        => from node in FindNode(socket.Node)
           from slot in node.Slots.Find(slot => slot.Port.Key == socket.Port)
           select (node, slot.Port, slot.Direction);

    internal Fin<Wire> RequireWire(Key id) => Wires.Find(wire => wire.Identity == id).ToFin(Fault.Of(SkiaReason.Missing, id));

    internal Seq<Wire> Without(Key id) => Wires.Filter(wire => wire.Identity != id).Strict();

    public Seq<Wire> ConnectedTo(Socket socket) => Wires.Filter(wire => wire.From == socket || wire.To == socket).Strict();

    public Seq<Wire> ConnectedToNode(Key nodeKey) => Wires.Filter(wire => wire.From.Node == nodeKey || wire.To.Node == nodeKey).Strict();
}
