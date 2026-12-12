using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rhino;

namespace Rasm.Rhino.Objects;

// --- [STATE] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed unsafe class NativeGeometryMorph : SpaceMorph, IDisposable {

    // --- [LIFECYCLE]

    private sealed class Owned : SafeHandleZeroOrMinusOneIsInvalid {
        public Owned(nint address) : base(ownsHandle: true) => SetHandle(address);
        protected override bool ReleaseHandle() {
            NativeMethods.rasm_rhino_morph_destroy((void*)handle);
            return true;
        }
    }

    private readonly Owned _owned;
    private readonly Seq<SpaceMorph> _sources;

    private NativeGeometryMorph(nint address, Seq<SpaceMorph> sources) {
        _owned = new(address);
        _sources = sources;
    }

    public void Dispose() => _owned.Dispose();

    // --- [CREATION]

    internal static IO<NativeGeometryMorph> Create(object subject, Entry<nint> entry, Seq<SpaceMorph> sources = default, Seq<GeometryBase> geometries = default) =>
        Products.Acquired(Native.WithGeometry(geometries, () => Native.Invoke(subject, entry)).Map(address => new NativeGeometryMorph(address, sources)));

    internal static bool CanBorrow(SpaceMorph morph) =>
        morph is NativeGeometryMorph geometry ? !geometry._owned.IsClosed : Native.SpaceMorphPointer(morph) != 0;

    internal readonly struct Borrowed : IDisposable {
        private readonly SpaceMorph _morph;
        private readonly Owned? _handle;

        public nint Address { get; }

        internal Borrowed(SpaceMorph morph) {
            _morph = morph;
            _handle = (morph as NativeGeometryMorph)?._owned;
            bool retained = false;
            try {
                _handle?.DangerousAddRef(ref retained);
                Address = retained ? _handle!.DangerousGetHandle() : Native.SpaceMorphPointer(morph);
            } catch (ObjectDisposedException) when (!retained) {
                _handle = null;
            }
        }

        public void Dispose() {
            _handle?.DangerousRelease();
            GC.KeepAlive(_morph);
        }
    }

    // --- [POINTS]

    public override Point3d MorphPoint(Point3d point) {
        using Borrowed morph = new(this);
        Point3d result = default;
        rasm_rhino_status status = NativeMethods.rasm_rhino_points_morph((void*)morph.Address, &point, 1, &result);
        GC.KeepAlive(_sources);
        return status.ToFin(point, result).ThrowIfFail();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ObjectMorphMode { Deform = 0, Rigid = 1 }

public static class ObjectMorphs {
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Guid> Apply(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, bool replace) =>
        Native.Call<Guid>(id, (_, result) => {
            using NativeGeometryMorph.Borrowed source = new(morph);
            return source.Address == 0
                ? rasm_rhino_status.unsupported
                : NativeMethods.rasm_rhino_objects_morph(new() { document = doc.RuntimeSerialNumber, id = id }, (void*)source.Address, new() {
                    mode = (rasm_rhino_object_morph_mode)mode,
                    replace = replace,
                    settings = new() { tolerance = morph.Tolerance, quick_preview = morph.QuickPreview, preserve_structure = morph.PreserveStructure },
                }, result);
        });
}
