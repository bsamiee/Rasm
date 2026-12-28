namespace Rasm.Geometry;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GeometryReason : IFaultReason {
    public static readonly GeometryReason Count = new("has the wrong number of elements");
    public static readonly GeometryReason Order = new("does not rise");
    public static readonly GeometryReason Shape = new("has the wrong shape");
    public static readonly GeometryReason Malformed = new("is malformed");
    public static readonly GeometryReason OutOfRange = new("is out of range");
    public static readonly GeometryReason Degenerate = new("is degenerate");
    public static readonly GeometryReason Singular = new("has no finite inverse");
    public static readonly GeometryReason Distorted = new("stretches its axes by different amounts");

    public string Message { get; }
}

[SmartEnum]
public sealed partial class MeshReason : IFaultReason {
    public static readonly MeshReason Invalid = new("states no mesh, place or setting that can be measured");
    public static readonly MeshReason Missing = new("is missing");
    public static readonly MeshReason OutOfMemory = new("needs more memory than there is");
    public static readonly MeshReason Unsupported = new("was built from other headers than these bindings");
    public static readonly MeshReason Failed = new("could not be measured");

    public string Message { get; }
}

[SmartEnum]
public sealed partial class StaticsReason : IFaultReason {
    public static readonly StaticsReason Unstable = new("has no line of thrust in compression");
    public static readonly StaticsReason Unsolved = new("left the solver without an answer");

    public string Message { get; }
}
