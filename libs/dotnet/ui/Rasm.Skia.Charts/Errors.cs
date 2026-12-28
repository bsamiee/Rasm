namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ChartReason : IFaultReason {
    public static readonly ChartReason Range = new("out of range");
    public static readonly ChartReason Order = new("out of order");
    public static readonly ChartReason Empty = new("without finite values");
    public static readonly ChartReason Missing = new("not found");
    public static readonly ChartReason Repeated = new("appears more than once");
    public static readonly ChartReason Uneven = new("different in length");
    public static readonly ChartReason Cyclic = new("flows back into itself");
    public static readonly ChartReason Unstackable = new("cannot be stacked");

    public string Message { get; }
}
