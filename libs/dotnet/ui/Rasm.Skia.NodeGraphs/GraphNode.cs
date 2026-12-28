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
    public bool Bidirectional { get; init; }
    public Option<int> Limit { get; init; } = 1;
    public Option<PortSide> Side { get; init; }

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

public sealed record NodeFrame(Key Key, string Title, Seq<Key> Nodes) {
    public Option<SKRect> Bounds { get; init; }
    public bool Collapsed { get; init; }

    internal Option<SKRect> Framed(HashMap<Key, SKRect> boxes, float margin)
        => Bounds.Map(static bounds => bounds.Standardized) || GraphBounds.Enclosing(Nodes.Choose(boxes.Find), margin);
}

public sealed record GraphNode(Key Key, string Title) {
    public Seq<Port> Inputs { get; init; }
    public Seq<Port> Outputs { get; init; }
    public Func<GraphLod, Option<View>> Body { get; init; } = static _ => None;
    public Option<Vector2> Size { get; init; }
    public bool Collapsed { get; init; }
    public Option<int> Rank { get; init; }
    public bool Pinned { get; init; }
    public Option<Icon> Icon { get; init; }
    public HashSet<StyleState> States { get; init; }

    internal Seq<(Port Port, PortDirection Direction, bool Output, int Index)> Slots
        => from side in Seq((Ports: Inputs, Direction: PortDirection.Input), (Ports: Outputs, Direction: PortDirection.Output))
           from slot in side.Ports.Map(static (port, index) => (Port: port, Index: index))
           select (slot.Port, slot.Port.Bidirectional ? PortDirection.Bidirectional : side.Direction, side.Direction.CanEmit, slot.Index);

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
    public static readonly PortSide Leading = new(-Vector2.UnitX);
    public static readonly PortSide Trailing = new(Vector2.UnitX);
    public static readonly PortSide Top = new(-Vector2.UnitY);
    public static readonly PortSide Bottom = new(Vector2.UnitY);

    public Vector2 Outward { get; }
}
