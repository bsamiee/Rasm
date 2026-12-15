namespace Rasm.UI;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class UIReason : IFaultReason {
    public static readonly UIReason Range = new("out of range");
    public static readonly UIReason Order = new("out of order");
    public static readonly UIReason Missing = new("not found");
    public static readonly UIReason Derived = new("states a derived fact");
    public static readonly UIReason Repeated = new("appears more than once");
    public static readonly UIReason Unreadable = new("cannot be read");
    public static readonly UIReason Refused = new("refused by the renderer");
    public static readonly UIReason Unfit = new("does not fit");

    public string Message { get; }
}
