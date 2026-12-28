using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using ObjCRuntime;
using Rasm.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum ShadingOutputs {
    None = (int)rhino_shading_flags.none,
    Captures = (int)rhino_shading_flags.captures,
    Prints = (int)rhino_shading_flags.prints,
}

// --- [SURFACES]

public sealed record ShadedSurface(Guid Object, Transform ToMaterialMeters, uint Slot) {
    public Seq<Guid> Within { get; init; }
    public Seq<ComponentIndex> Faces { get; init; }
    public Option<TextureMapping> Mapping { get; init; }
    public bool Translucent { get; init; }

    internal static unsafe T Rows<T>(Seq<ShadedSurface> surfaces, Func<ReadOnlySpan<rhino_shaded_surface>, T> written) {
        Seq<ShadedSurface> stated = surfaces.Strict();
        Guid[] outer = [.. stated.Bind(static row => row.Within)];
        ComponentIndex[] parts = [.. stated.Bind(static row => row.Faces)];
        fixed (Guid* ids = outer)
        fixed (ComponentIndex* faces = parts) {
            (nint firstOuter, nint firstFace) = ((nint)ids, (nint)faces);
            rhino_shaded_surface[] rows = [.. stated.Zip(
                stated.Scan((Outer: 0, Face: 0), static (at, row) => (at.Outer + row.Within.Count, at.Face + row.Faces.Count)),
                (row, at) => new rhino_shaded_surface {
                    object_to_material_meters = row.ToMaterialMeters,
                    faces = (ComponentIndex*)firstFace + at.Face,
                    face_count = (nuint)row.Faces.Count,
                    instances_outermost_first = (Guid*)firstOuter + at.Outer,
                    instance_count = (nuint)row.Within.Count,
                    texture_mapping = (void*)row.Mapping.Map(static held => ConstPointer(held)).IfNone(nint.Zero),
                    @object = row.Object,
                    slot = row.Slot,
                    translucent = row.Translucent,
                })];
            T result = written(rows);
            GC.KeepAlive(stated);
            return result;
        }
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(CommonObject value);
}

public sealed record ShadingEnvironment(IMTLTexture Radiance, IMTLTexture Filtered) {
    public Quaternion ToMap { get; init; } = Quaternion.Identity;
    public Vector3 Gain { get; init; } = Vector3.One;
    public UnitsNet.Luminance White { get; init; } = UnitsNet.Luminance.FromNits(100d);

    internal unsafe rhino_shading_environment Row {
        get {
            rhino_shading_environment row = new() {
                radiance_texture = (void*)(nint)Radiance.Handle, filtered_texture = (void*)(nint)Filtered.Handle, white_nits = (float)White.Nits,
            };
            new Vector4(ToMap.X, ToMap.Y, ToMap.Z, ToMap.W).CopyTo(row.document_to_map_quaternion);
            Gain.CopyTo(row.gain_rgb);
            return row;
        }
    }
}

// --- [VIEWS]

public enum ShadingMoment {
    Changed = (int)rhino_shading_event_kind.changed,
    FinishBeforeReturn = (int)rhino_shading_event_kind.finish_before_return,
    Closed = (int)rhino_shading_event_kind.closed,
}

public sealed record ShadingChange(Guid Viewport, ulong Generation, ShadingMoment Moment) {
    internal static Fin<ShadingChange> Of(rhino_shading_event raised)
        => Conversions.Known(raised.kind).Map(kind => new ShadingChange(raised.viewport, raised.generation, (ShadingMoment)kind));
}

// --- [PIXELS]

public sealed record ShadingArea(uint Slot, Rectangle Pixels, int VisiblePixels, Fin<Unit> Placed) {
    internal static ShadingArea Of(rhino_shading_area row)
        => new(row.slot, new Rectangle((int)row.first_pixel_x, (int)row.first_pixel_y, (int)row.pixel_width, (int)row.pixel_height), (int)row.visible_pixels,
            row.status.ToFin(row.slot, unit));
}

public sealed record ShadingPixels(System.Drawing.Point First, int Spacing) {
    public Option<IMTLTexture> Places { get; init; }
    public Option<IMTLTexture> Steps { get; init; }
    public Option<IMTLTexture> Slots { get; init; }
    public Option<IMTLTexture> Frames { get; init; }

    internal unsafe rhino_shading_pixels Row {
        get {
            return new() {
                place_meters_rgba32float = Address(Places), step_meters_per_pixel_rgba16float = Address(Steps), slot_r32uint = Address(Slots), frame_rgba16snorm = Address(Frames),
                first_pixel_x = (uint)First.X, first_pixel_y = (uint)First.Y, pixels_per_texel = (uint)Spacing,
            };

            static void* Address(Option<IMTLTexture> texture) => (void*)texture.Map(static held => (nint)held.Handle).IfNone(nint.Zero);
        }
    }
}

public sealed record ShadingMap(IMTLTexture Texture, params Seq<int> Floats) {
    internal unsafe rhino_shading_map Row {
        get {
            rhino_shading_map row = new() { texture = (void*)(nint)Texture.Handle };
            Span<byte> lanes = row.texel_float_of_lane;
            lanes.Fill(HostNative.rhino_shading_unused_lane);
            Floats.Map(static place => (byte)place).ToArray().CopyTo(lanes);
            return row;
        }
    }
}

public sealed record ShadingFinish(uint Slot, material_texel Mean, System.Drawing.Point First, int Spacing) {
    public Seq<ShadingMap> Maps { get; init; }
    public bool Unlit { get; init; }

    internal static unsafe T Rows<T>(Seq<ShadingFinish> finishes, Func<ReadOnlySpan<rhino_shading_finish>, T> written) {
        Seq<ShadingFinish> stated = finishes.Strict();
        rhino_shading_map[] maps = [.. stated.Bind(static finish => finish.Maps).Map(static map => map.Row)];
        material_texel[] means = [.. stated.Map(static finish => finish.Mean)];
        fixed (rhino_shading_map* mapped = maps)
        fixed (material_texel* texels = means) {
            (nint firstMap, nint firstMean) = ((nint)mapped, (nint)texels);
            rhino_shading_finish[] rows = [.. stated.Zip(stated.Scan((Mean: 0, Map: 0), static (at, finish) => (at.Mean + 1, at.Map + finish.Maps.Count)),
                (finish, at) => new rhino_shading_finish {
                    mean_texel = (material_texel*)firstMean + at.Mean,
                    maps = (rhino_shading_map*)firstMap + at.Map,
                    map_count = (nuint)finish.Maps.Count,
                    slot = finish.Slot,
                    first_pixel_x = (uint)finish.First.X,
                    first_pixel_y = (uint)finish.First.Y,
                    pixels_per_texel = (uint)finish.Spacing,
                    unlit = finish.Unlit,
                })];
            T result = written(rows);
            GC.KeepAlive(stated);
            return result;
        }
    }
}

// --- [LEASES]

public sealed unsafe class ShadingLease {
    private readonly nint _lease;
    private readonly rhino_shading_view _view;

    public Guid Viewport => _view.viewport;
    public ulong Generation => _view.generation;
    public Size Pixels => new((int)_view.pixel_width, (int)_view.pixel_height);
    public IMTLDevice Device { get; }

    private ShadingLease(nint lease, rhino_shading_view view, IMTLDevice device) => (_lease, _view, Device) = (lease, view, device);

    internal static IO<ShadingLease> Open(rhino_handle shading, Guid viewport)
        => from opened in Scopes.Acquired(
               Native.Call<(rhino_shading_view View, nint Lease)>(viewport, (session, opened) =>
                   HostNative.rhino_shading_lease_open(session, shading, viewport, &opened->View, (rhino_shading_lease**)&opened->Lease)),
               static held => IO.lift(() => HostNative.rhino_shading_lease_close((rhino_shading_lease*)held.Lease)))
           from device in Calls.Of(() => Runtime.GetINativeObject<IMTLDevice>((nint)opened.View.metal_device, owns: false))
           select new ShadingLease(opened.Lease, opened.View, device);

    public IO<Seq<ShadingArea>> Areas
        => IO.lift(() => Native.Rows<rhino_shading_area, ShadingArea>(Viewport, ShadingArea.Of, rows => HostNative.rhino_shading_lease_areas((rhino_shading_lease*)_lease, *rows), this));

    public IO<Unit> Read(ShadingPixels pixels)
        => IO.lift(() => Native.Value<Unit>(Viewport, _ => {
            rhino_shading_pixels wanted = pixels.Row;
            return HostNative.rhino_shading_lease_read((rhino_shading_lease*)_lease, &wanted);
        }, this, pixels));

    public IO<Unit> Finish(Seq<ShadingFinish> finishes)
        => IO.lift(() => Native.Value<Unit>(Viewport, _ => ShadingFinish.Rows(finishes, rows => {
            fixed (rhino_shading_finish* first = rows)
                return HostNative.rhino_shading_lease_finish((rhino_shading_lease*)_lease, first, (nuint)rows.Length);
        }), this));
}

// --- [SHADING]

public sealed unsafe class SurfaceShading {
    private readonly rhino_handle _shading;

    private SurfaceShading(rhino_handle shading) => _shading = shading;

    public static IO<SurfaceShading> Open(RhinoDoc document, Func<ShadingChange, IO<Unit>> on, ShadingOutputs outputs = ShadingOutputs.None)
        => from scope in IO.env
           from handle in Native.Register<Func<rhino_shading_event, Fin<rhino_status>>>(document.RuntimeSerialNumber,
               raised => ShadingChange.Of(raised).Bind(change => Session.Run(on(change).Scoped(Some(scope)), nameof(SurfaceShading))).Map(static _ => rhino_status.done),
               (session, context, handle) => HostNative.rhino_shading_register(session, document.RuntimeSerialNumber, (rhino_shading_flags)outputs,
                   new() { on = &Raised, released = &Native.Released, context = context }, handle))
           select new SurfaceShading(handle);

    public IO<Unit> Set(Seq<ShadedSurface> surfaces)
        => Native.Call<Unit>(nameof(ShadedSurface), (session, _) => {
            nint held = (nint)session;
            return ShadedSurface.Rows(surfaces, rows => {
                fixed (rhino_shaded_surface* first = rows)
                    return HostNative.rhino_shading_surfaces_set((rhino_session*)held, _shading, first, (nuint)rows.Length);
            });
        });

    public IO<Unit> Light(Option<ShadingEnvironment> environment)
        => Native.Call<Unit>(nameof(ShadingEnvironment), (session, _) => {
            nint held = (nint)session;
            rhino_status answered = Native.Sent<rhino_shading_environment, rhino_status>(environment.Map(static stated => stated.Row),
                row => HostNative.rhino_shading_environment_set((rhino_session*)held, _shading, row));
            GC.KeepAlive(environment);
            return answered;
        });

    public IO<ShadingLease> Lease(Guid viewport) => ShadingLease.Open(_shading, viewport);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rhino_status Raised(void* context, rhino_shading_event* raised)
        => Native.Dispatch<Func<rhino_shading_event, Fin<rhino_status>>>(context, send => send(*raised));
}
