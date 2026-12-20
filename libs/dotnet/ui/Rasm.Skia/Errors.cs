namespace Rasm.Skia;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SkiaReason : IFaultReason {
    public static readonly SkiaReason Range = new("out of range");
    public static readonly SkiaReason Order = new("out of order");
    public static readonly SkiaReason Missing = new("not found");
    public static readonly SkiaReason Derived = new("states a derived fact");
    public static readonly SkiaReason Repeated = new("appears more than once");
    public static readonly SkiaReason Unreadable = new("cannot be read");
    public static readonly SkiaReason Refused = new("refused by the renderer");
    public static readonly SkiaReason Unfit = new("does not fit");

    public string Message { get; }
}
