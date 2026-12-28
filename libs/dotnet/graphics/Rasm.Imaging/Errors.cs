namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ImagingReason : IFaultReason {
    public static readonly ImagingReason Range = new("out of range");
    public static readonly ImagingReason Mismatch = new("mismatched");
    public static readonly ImagingReason NoSamples = new("no samples");
    public static readonly ImagingReason Miscounted = new("wrong count");
    public static readonly ImagingReason Degenerate = new("degenerate");
    public static readonly ImagingReason NoInverse = new("not invertible");
    public static readonly ImagingReason UnknownFormat = new("unknown format");
    public static readonly ImagingReason Unsupported = new("unsupported");
    public static readonly ImagingReason Malformed = new("malformed");
    public static readonly ImagingReason Refused = new("refused");
    public static readonly ImagingReason Unreadable = new("unreadable");
    public static readonly ImagingReason Damaged = new("damaged");
    public static readonly ImagingReason Oversize = new("too large");
    public static readonly ImagingReason Missing = new("not found");
    public static readonly ImagingReason Repeated = new("repeated");
    public static readonly ImagingReason StageBorder = new("crosses stage border");

    public string Message { get; }
}
