namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GraphReason : IFaultReason {
    public static readonly GraphReason Missing = new(nameof(Missing), "is not in the graph");
    public static readonly GraphReason Repeated = new(nameof(Repeated), "is there already");
    public static readonly GraphReason Direction = new(nameof(Direction), "runs the other way");
    public static readonly GraphReason SelfLoop = new(nameof(SelfLoop), "is on the same node");
    public static readonly GraphReason Mismatch = new(nameof(Mismatch), "takes another type");
    public static readonly GraphReason Full = new(nameof(Full), "holds no more wires");
    public static readonly GraphReason Cycle = new(nameof(Cycle), "leads back to itself");
    public static readonly GraphReason Range = new(nameof(Range), "is out of range");
    public static readonly GraphReason Blocked = new(nameof(Blocked), "has no way around the nodes");

    public string Message { get; }
}
