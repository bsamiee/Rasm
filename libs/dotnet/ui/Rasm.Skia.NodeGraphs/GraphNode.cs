using System.Numerics;
using Rasm.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PortType(Key Key) {
    public Option<ColorValue> Color { get; init; }
}

public sealed record Port(Key Key, PortType Type) {
    public Option<string> Name { get; init; }
    public Option<PortDirection> Direction { get; init; }
    public Option<int> Limit { get; init; } = 1;
    public PortSide Side { get; init; } = PortSide.Auto;

    internal bool Accepts(int connected) => Limit.ForAll(most => connected < most);
}

public sealed record Socket(Key Node, Key Port);

public sealed record Wire(Socket From, Socket To) {
    public Option<Key> Id { get; init; }
    public Seq<Vector2> Relays { get; init; }
    public Option<string> Label { get; init; }
    public Option<RouteMode> Routing { get; init; }
    public Option<string> Description { get; init; }
    public HashSet<StyleState> States { get; init; }
    public float HitWidth { get; init; }
    public float Clearance { get; init; }

    public Key Identity => Id.IfNone(() => Key.Composed(From.Node, From.Port, To.Node, To.Port));
}

public closed record NodeFrame(Key Key, string Title) {
    public sealed record Members(Key Key, string Title, Seq<Key> Nodes) : NodeFrame(Key, Title);

    public sealed record Bounds(Key Key, string Title, SKRect Frame) : NodeFrame(Key, Title);

    public bool Collapsed { get; init; }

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

    internal Seq<(Port Port, PortDirection Direction, bool Output, int Index)> Slots
        => from side in Seq((Ports: Inputs, Direction: PortDirection.Input), (Ports: Outputs, Direction: PortDirection.Output))
           from slot in side.Ports.Map(static (port, index) => (Port: port, Index: index))
           select (slot.Port, slot.Port.Direction.IfNone(side.Direction), side.Direction.CanEmit, slot.Index);

    internal int Rows(PhysicalAxis flow) => !Collapsed && flow == PhysicalAxis.Horizontal ? 1 + int.Max(Inputs.Count, Outputs.Count) : 1;

    internal static Vector2 SafeCell(Vector2 cell)
        => new(cell.X is > 0f and < float.PositiveInfinity ? cell.X : 1f, cell.Y is > 0f and < float.PositiveInfinity ? cell.Y : 1f);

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
