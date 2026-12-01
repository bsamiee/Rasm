namespace Rasm.Imaging;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ImagingReason : IFaultReason {
    public static readonly ImagingReason Range = new("out of range");
    public static readonly ImagingReason Mismatch = new("mismatched");
    public static readonly ImagingReason Empty = new("no samples");
    public static readonly ImagingReason Miscounted = new("wrong count");
    public static readonly ImagingReason Degenerate = new("degenerate");
    public static readonly ImagingReason NoInverse = new("not invertible");
    public static readonly ImagingReason UnknownFormat = new("unknown format");
    public static readonly ImagingReason Unsupported = new("unsupported");
    public static readonly ImagingReason Malformed = new("malformed");
    public static readonly ImagingReason Refused = new("refused");
    public static readonly ImagingReason Unreadable = new("unreadable");
    public static readonly ImagingReason Oversize = new("too large");
    public static readonly ImagingReason Missing = new("not found");

    public string Message { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextValidation {
    internal static Fault<ImagingReason>? Parsed<T>(string? value, Func<string, Fin<T>> read, out T? item) where T : class {
        Fin<Option<T>> parsed = Optional(value).Traverse(read).As();
        item = parsed.ToOption().Bind(static held => held).ValueUnsafe();
        return parsed.Match(Succ: static _ => null, Fail: static error => error.Filter<Fault<ImagingReason>>().Head as Fault<ImagingReason>);
    }
}
