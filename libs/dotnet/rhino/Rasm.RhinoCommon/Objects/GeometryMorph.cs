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

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class MorphPlacement {
    public static readonly MorphPlacement InPlace = new(replaces: true);
    public static readonly MorphPlacement Copy = new(replaces: false);

    internal bool Replaces { get; }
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

internal sealed class PointSpaceMorph(Func<Point3d, Point3d> map) : SpaceMorph {

    // --- [POINTS]

    private readonly Func<Point3d, Point3d> _map = map;

    public override Point3d MorphPoint(Point3d point) => _map(point);

    internal static PointSpaceMorph Sequence(Seq<SpaceMorph> parts) {
        Seq<Func<Point3d, Point3d>> maps = parts.Map(Mapping).Strict();
        return new(point => maps.Fold(point, static (at, map) => map(at)));
    }

    internal static Func<Point3d, Point3d> Mapping(SpaceMorph morph) => morph is PointSpaceMorph managed ? managed._map : morph.MorphPoint;

    // --- [APPLICATION]

    internal static rasm_rhino_morph_settings Settings(SpaceMorph morph)
        => new() { tolerance = morph.Tolerance, preserve_structure = morph.PreserveStructure, quick_preview = morph.QuickPreview };

    internal static Fin<Unit> Apply(SpaceMorph morph, rasm_rhino_morph_settings settings, Func<SpaceMorph, bool> apply, object subject, Option<int> index = default) {
        Application configured = new(Mapping(morph)) { Tolerance = settings.tolerance, PreserveStructure = settings.preserve_structure, QuickPreview = settings.quick_preview };
        bool accepted = apply(configured);
        return configured.Failure.Match(Some: Fin.Fail<Unit>, None: () => Fault.Unless(accepted, RhinoReason.Declined, subject, index));
    }

    private sealed class Application(Func<Point3d, Point3d> map) : SpaceMorph {
        private Error? _failure;

        public Option<Error> Failure => Optional(Volatile.Read(ref _failure));

        public override Point3d MorphPoint(Point3d point)
            => Volatile.Read(ref _failure) is null ? Try.lift(() => map(point)).Run().IfFail(error => {
                _ = Interlocked.CompareExchange(ref _failure, error, comparand: null);
                return point;
            }) : point;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectMorphs {
    public static IO<Guid> Apply(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, MorphPlacement placement)
        => IO.lift(() => PointSpaceMorph.Settings(morph)).Bind(settings => Apply(doc, id, morph, mode, placement, settings));

    internal static IO<Guid> Apply(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, MorphPlacement placement, rasm_rhino_morph_settings settings)
        => (from subject in IO.lift(() => Editable(doc, id))
            from deformable in IO.lift(() => Fault.Unless(mode == ObjectMorphMode.Rigid || subject is not InstanceObject, RhinoReason.Unsupported, (subject.ObjectType, id)))
            from edited in Commits.Joined(doc, "Morph object", Native.Available && NativeGeometryMorph.CanBorrow(morph)
                ? ApplyNative(doc, id, morph, mode, placement, settings)
                : ApplyManaged(doc, subject, morph, mode, placement, settings))
            select edited).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Guid> ApplyNative(RhinoDoc doc, Guid id, SpaceMorph morph, ObjectMorphMode mode, MorphPlacement placement, rasm_rhino_morph_settings settings)
        => Native.Call<Guid>(id, (_, result) => {
            using NativeGeometryMorph.Borrowed source = new(morph);
            return source.Address == 0
                ? rasm_rhino_status.unsupported
                : NativeMethods.rasm_rhino_objects_morph(new() { document = doc.RuntimeSerialNumber, id = id }, (void*)source.Address, new() {
                    mode = mode.Native,
                    replace = placement.Replaces,
                    settings = settings,
                }, result);
        });

    private static IO<Guid> ApplyManaged(RhinoDoc doc, RhinoObject original, SpaceMorph morph, ObjectMorphMode mode, MorphPlacement placement, rasm_rhino_morph_settings settings)
        => from id in IO.pure(original.Id)
           let serial = original.RuntimeSerialNumber
           from result in mode == ObjectMorphMode.Rigid
               ? Rigid(original, morph, settings).Bind(transform => Write(doc, id, serial, current =>
                   Conversions.Required(Conversions.Present(doc.Objects.Transform(current, transform, placement.Replaces)), subject: id)))
               : Deformed(original, morph, settings).Bind(valid => Write(doc, id, serial, current => placement.Replaces
                   ? Fault.Unless(doc.Objects.Replace(id, valid, ignoreModes: false), RhinoReason.Declined, id).Map(_ => id)
                   : Conversions.Required(Conversions.Present(doc.Objects.Add(valid, current.Attributes)), subject: id))).Bracket()
           select result;

    private static IO<Transform> Rigid(RhinoObject original, SpaceMorph morph, rasm_rhino_morph_settings settings)
        => IO.lift(() => {
            Plane frame = original.ObjectFrame(RhinoObject.ObjectFrameFlags.ReturnUnset) is { IsValid: true } existing
                ? existing
                : new Plane(original.Geometry.GetBoundingBox(accurate: false).Center, Vector3d.ZAxis);
            Plane moved = frame;
            return from morphed in PointSpaceMorph.Apply(morph, settings, configured => configured.Morph(ref moved), original.Id)
                   from valid in Fault.Unless(moved.IsValid, RhinoReason.Invalid, original.Id)
                   select Transform.PlaneToPlane(frame, moved);
        });

    private static IO<GeometryBase> Deformed(RhinoObject original, SpaceMorph morph, rasm_rhino_morph_settings settings)
        => from copy in use(Products.Of(original.DuplicateGeometry))
           from staged in copy is Extrusion extrusion
               ? from brep in use(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)))
                 from copied in IO.lift(() => UserData.Copy(extrusion, brep))
                 select brep
               : IO.pure(copy)
           let options = settings with { preserve_structure = settings.preserve_structure && copy is not Extrusion && staged is not Brep { Faces.Count: > 1 } }
           from morphed in IO.lift(() => PointSpaceMorph.Apply(morph, options, configured => configured.Morph(staged), original.Id))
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
