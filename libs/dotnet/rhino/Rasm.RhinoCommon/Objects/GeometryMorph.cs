using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Rasm.RhinoCommon.Document;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ObjectMorphMode {
    public static readonly ObjectMorphMode Deform = new(rasm_rhino_object_morph_mode.deform);
    public static readonly ObjectMorphMode Rigid = new(rasm_rhino_object_morph_mode.rigid);

    internal rasm_rhino_object_morph_mode Native { get; }
}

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

    internal static IO<NativeGeometryMorph> Create(object subject, Entry<nint> entry, Seq<SpaceMorph> sources = default, Seq<GeometryBase> geometries = default)
        => Products.Acquired(Native.WithGeometry(geometries, () => Native.Invoke(subject, entry)).Map(address => new NativeGeometryMorph(address, sources)));

    internal static bool CanBorrow(SpaceMorph morph)
        => morph is NativeGeometryMorph geometry ? !geometry._owned.IsClosed : Native.SpaceMorphPointer(morph) != 0;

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
        return status is rasm_rhino_status.done ? result : status.ToFin(point, result).ThrowIfFail();
    }
}

internal sealed class PointSpaceMorph(Func<Point3d, Point3d> map, Seq<SpaceMorph> parts = default) : SpaceMorph {

    // --- [POINTS]

    private readonly Func<Point3d, Point3d> _map = map;
    private readonly Seq<SpaceMorph> _parts = parts;
    private volatile Error? _failure;

    public override Point3d MorphPoint(Point3d point) {
        try {
            return _failure is null ? _map(point) : point;
        } catch (Exception thrown) {
            _failure ??= Error.New(thrown);
            return point;
        }
    }

    internal static PointSpaceMorph Sequence(Seq<SpaceMorph> parts) {
        Seq<Func<Point3d, Point3d>> maps = parts.Map(Mapping).Strict();
        return new(point => maps.Fold(point, static (at, map) => map(at)), parts);
    }

    internal static Seq<Point3d> Mapped(SpaceMorph morph, Seq<Point3d> points) => Held(morph, settings: null, () => points.Map(Mapping(morph)).Strict());

    private static Func<Point3d, Point3d> Mapping(SpaceMorph morph) => morph is PointSpaceMorph managed ? managed._map : morph.MorphPoint;

    // --- [SETTINGS]

    internal static rasm_rhino_morph_settings Settings(SpaceMorph morph) {
        lock (morph)
            return new() { tolerance = morph.Tolerance, preserve_structure = morph.PreserveStructure, quick_preview = morph.QuickPreview };
    }

    internal static Fin<T> WithSettings<T>(SpaceMorph morph, rasm_rhino_morph_settings settings, Func<PointSpaceMorph, Fin<T>> apply)
        => Held(morph, settings, () => apply(new PointSpaceMorph(Mapping(morph)) {
            Tolerance = settings.tolerance,
            PreserveStructure = settings.preserve_structure,
            QuickPreview = settings.quick_preview,
        }));

    private static T Held<T>(SpaceMorph morph, rasm_rhino_morph_settings? settings, Func<T> work)
        => toSeq(Shared(morph).Distinct().OrderBy(RuntimeHelpers.GetHashCode)).Fold(work, (next, part) => () => {
            lock (part) {
                rasm_rhino_morph_settings prior = Settings(part);
                try {
                    Set(part, settings ?? prior);
                    return next();
                } finally {
                    Set(part, prior);
                }
            }
        })();

    private static Seq<SpaceMorph> Shared(SpaceMorph morph) => morph is PointSpaceMorph managed ? managed._parts.Bind(Shared) : [morph];

    private static void Set(SpaceMorph morph, rasm_rhino_morph_settings settings)
        => (morph.Tolerance, morph.PreserveStructure, morph.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview);

    // --- [APPLICATION]

    internal Fin<Unit> Apply(Func<bool> apply, object subject, Option<int> index = default) {
        _failure = null;
        bool accepted = apply();
        return _failure is { } failure ? failure : Fault.Unless(accepted, RhinoReason.Declined, subject, index);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectMorphs {
    public static IO<Guid> Apply(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, bool replace)
        => Apply(doc, id, morph, mode, replace, settings: null);

    internal static IO<Guid> Apply(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, bool replace, rasm_rhino_morph_settings? settings)
        => (from configured in IO.lift(() => settings ?? PointSpaceMorph.Settings(morph))
            from edited in Commits.Joined(doc, "Morph object", NativeAvailable && NativeGeometryMorph.CanBorrow(morph)
                ? ApplyNative(doc, id, morph, mode, replace, configured)
                : ApplyManaged(doc, id, morph, mode, replace, configured))
            select edited).OnUiThread();

    [SupportedOSPlatformGuard("macos")]
    private static bool NativeAvailable => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Guid> ApplyNative(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, bool replace, rasm_rhino_morph_settings settings)
        => Native.Call<Guid>(id, (_, result) => {
            using NativeGeometryMorph.Borrowed source = new(morph);
            return source.Address == 0
                ? rasm_rhino_status.unsupported
                : NativeMethods.rasm_rhino_objects_morph(new() { document = doc.RuntimeSerialNumber, id = id }, (void*)source.Address, new() {
                    mode = mode.Native,
                    replace = replace,
                    settings = settings,
                }, result);
        });

    private static IO<Guid> ApplyManaged(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, bool replace, rasm_rhino_morph_settings settings)
        => from original in IO.lift(() => Editable(doc, id))
           let serial = original.RuntimeSerialNumber
           from result in mode == ObjectMorphMode.Rigid || original is InstanceObject
               ? Rigid(original, morph, settings).Bind(transform => Write(doc, id, serial, current =>
                   Conversions.Required(Conversions.Present(doc.Objects.Transform(current, transform, replace)), subject: id)))
               : Deformed(original, morph, settings).Bind(valid => Write(doc, id, serial, current => replace
                   ? Fault.Unless(doc.Objects.Replace(id, valid, ignoreModes: false), RhinoReason.Declined, id).Map(_ => id)
                   : Conversions.Required(Conversions.Present(doc.Objects.Add(valid, current.Attributes)), subject: id))).Bracket()
           select result;

    private static IO<Transform> Rigid(RhinoObject original, SpaceMorph morph, rasm_rhino_morph_settings settings)
        => IO.lift(() => {
            Guid id = original.Id;
            Plane frame = original.ObjectFrame(RhinoObject.ObjectFrameFlags.ReturnUnset) is { IsValid: true } existing
                ? existing
                : new Plane(original.Geometry.GetBoundingBox(accurate: false).Center, Vector3d.ZAxis);
            return PointSpaceMorph.WithSettings(morph, settings, configured => {
                Plane moved = frame;
                return from morphed in configured.Apply(() => configured.Morph(ref moved), id)
                       from valid in Fault.Unless(moved.IsValid, RhinoReason.Invalid, id)
                       select Transform.PlaneToPlane(frame, moved);
            });
        });

    private static IO<GeometryBase> Deformed(RhinoObject original, SpaceMorph morph, rasm_rhino_morph_settings settings)
        => from copy in use(Products.Of(original.DuplicateGeometry))
           from staged in copy is Extrusion extrusion
               ? from brep in use(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)))
                 from copied in IO.lift(() => UserData.Copy(extrusion, brep))
                 select brep
               : IO.pure(copy)
           let options = settings with { preserve_structure = settings.preserve_structure && copy is not Extrusion && staged is not Brep { Faces.Count: > 1 } }
           from morphed in IO.lift(Fin<Unit> () => PointSpaceMorph.WithSettings(morph, options, configured => configured.Apply(() => configured.Morph(staged), original.Id)))
           from valid in Products.Of(() => staged)
           select valid;

    private static IO<Guid> Write(RhinoDoc doc, Guid id, uint serial, Func<RhinoObject, Fin<Guid>> write)
        => IO.lift(env => {
            env.Token.ThrowIfCancellationRequested();
            return Editable(doc, id, serial).Bind(write);
        });

    private static Fin<RhinoObject> Editable(RhinoDoc doc, Guid id, Option<uint> serial = default)
        => from found in Conversions.Required(doc.Objects.FindId(id))
           from same in Fault.Unless(serial.ForAll(prior => prior == found.RuntimeSerialNumber), RhinoReason.Mismatched, id)
           from editable in Fault.Unless(!found.IsReference && !found.IsLocked && doc.Layers[found.Attributes.LayerIndex] is { IsLocked: false }, RhinoReason.Declined, id)
           select found;
}
