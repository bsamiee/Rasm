namespace Rasm.Geometry;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GeometryReason : IFaultReason {
    public static readonly GeometryReason Count = new("wrong element count");
    public static readonly GeometryReason Order = new("out of order");
    public static readonly GeometryReason Shape = new("wrong shape");
    public static readonly GeometryReason Range = new("out of range");
    public static readonly GeometryReason Degenerate = new("degenerate extent");
    public static readonly GeometryReason Singular = new("singular map");
    public static readonly GeometryReason Distortion = new("map distorts distance unevenly");
    public static readonly GeometryReason Unstable = new("no line of thrust fits");
    public static readonly GeometryReason Unsolved = new("solver stopped without an answer");

    public string Message { get; }
}
