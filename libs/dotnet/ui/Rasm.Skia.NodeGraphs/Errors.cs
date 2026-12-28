namespace Rasm.Skia.NodeGraphs;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GraphReason : IFaultReason {
    public static readonly GraphReason Range = new("out of range");
    public static readonly GraphReason Order = new("out of order");
    public static readonly GraphReason Missing = new("not found");
    public static readonly GraphReason Repeated = new("appears more than once");
    public static readonly GraphReason Unfit = new("does not fit");

    public string Message { get; }
}
