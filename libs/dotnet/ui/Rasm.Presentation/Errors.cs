namespace Rasm.Presentation;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PresentationReason : IFaultReason {
    public static readonly PresentationReason Range = new("out of range");
    public static readonly PresentationReason Order = new("out of order");
    public static readonly PresentationReason Missing = new("not found");
    public static readonly PresentationReason Derived = new("states a derived fact");
    public static readonly PresentationReason Repeated = new("appears more than once");
    public static readonly PresentationReason Unreadable = new("cannot be read");
    public static readonly PresentationReason Refused = new("refused by the renderer");
    public static readonly PresentationReason Unfit = new("does not fit");

    public string Message { get; }
}
