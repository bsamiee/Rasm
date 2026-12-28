namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class EditingReason : IFaultReason {
    public static readonly EditingReason Range = new("out of range", nameof(Range));
    public static readonly EditingReason Order = new("out of order", nameof(Order));
    public static readonly EditingReason Missing = new("not found", nameof(Missing));
    public static readonly EditingReason ReadOnly = new("cannot be changed", nameof(ReadOnly));
    public static readonly EditingReason Repeated = new("appears more than once", nameof(Repeated));
    public static readonly EditingReason Unreadable = new("cannot be read", nameof(Unreadable));
    public static readonly EditingReason Unfit = new("does not fit", nameof(Unfit));

    public string Message { get; }

    internal string Name { get; }
}
