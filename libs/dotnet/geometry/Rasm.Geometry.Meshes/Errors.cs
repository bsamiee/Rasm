namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MeshReason : IFaultReason {
    public static readonly MeshReason Invalid = new("states no mesh, place or setting that can be measured");
    public static readonly MeshReason Missing = new("is missing");
    public static readonly MeshReason OutOfMemory = new("needs more memory than there is");
    public static readonly MeshReason Unsupported = new("was built from other headers than these bindings");
    public static readonly MeshReason Failed = new("could not be measured");

    public string Message { get; }
}
