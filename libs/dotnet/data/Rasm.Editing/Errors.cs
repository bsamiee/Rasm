namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EditingReason : IFaultReason {
    public static readonly EditingReason Range = new("out of range");
    public static readonly EditingReason Order = new("out of order");
    public static readonly EditingReason Missing = new("not found");
    public static readonly EditingReason ReadOnly = new("cannot be changed");
    public static readonly EditingReason Repeated = new("appears more than once");
    public static readonly EditingReason Unreadable = new("cannot be read");
    public static readonly EditingReason Unfit = new("does not fit");

    public string Message { get; }
}
