using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Shading;
using ObjCRuntime;
using Rasm.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ShadedSurface(ReachedSurface Reached, TextureMapping Mapping, Transform ToMaterialMeters, bool Translucent);

internal sealed unsafe class SurfaceShading {
    private readonly rhino_handle _shading;

    private SurfaceShading(rhino_handle shading) => _shading = shading;

    internal static IO<SurfaceShading> Open(RhinoDoc document, Func<rhino_shading_event, IO<Unit>> changed)
        => from scope in IO.env
           from handle in Native.Register<Func<rhino_shading_event, Fin<rhino_status>>>(document.RuntimeSerialNumber,
               raised => Session.Run(changed(raised).Scoped(Some(scope)), nameof(SurfaceShading)).Map(static _ => rhino_status.done),
               (session, context, handle) => HostNative.rhino_shading_register(session, document.RuntimeSerialNumber, rhino_shading_flags.none,
                   new() { @on = &Raised, released = &Native.Released, context = context }, handle))
           select new SurfaceShading(handle);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static rhino_status Raised(void* context, rhino_shading_event* raised)
        => Native.Dispatch<Func<rhino_shading_event, Fin<rhino_status>>>(context, send => send(*raised));

    // --- [SURFACES]

    internal IO<Unit> Set(Seq<ShadedSurface> surfaces)
        => Native.Call<Unit>(nameof(ShadedSurface), (session, _) => {
            Guid[] outer = [.. surfaces.Bind(static row => row.Reached.Placed.Within).Map(static held => held.Id)];
            ComponentIndex[] parts = [.. surfaces.Bind(static row => row.Reached.Faces)];
            fixed (Guid* ids = outer)
            fixed (ComponentIndex* faces = parts) {
                (nint firstOuter, nint firstFace) = ((nint)ids, (nint)faces);
                rhino_shaded_surface[] rows = [.. surfaces.Zip(
                    surfaces.Scan((Slot: 0u, Outer: 0, Face: 0), static (at, row) => (at.Slot + 1u, at.Outer + row.Reached.Placed.Within.Count, at.Face + row.Reached.Faces.Count)),
                    (row, at) => new rhino_shaded_surface {
                        object_to_material_meters = row.ToMaterialMeters,
                        faces = (ComponentIndex*)firstFace + at.Face,
                        face_count = (nuint)row.Reached.Faces.Count,
                        instances_outermost_first = (Guid*)firstOuter + at.Outer,
                        instance_count = (nuint)row.Reached.Placed.Within.Count,
                        texture_mapping = (void*)ConstPointer(row.Mapping),
                        @object = row.Reached.Placed.Object.Id,
                        slot = at.Slot,
                        translucent = row.Translucent,
                    })];
                fixed (rhino_shaded_surface* first = rows) {
                    rhino_status status = HostNative.rhino_shading_surfaces_set(session, _shading, first, (nuint)rows.Length);
                    GC.KeepAlive(surfaces);
                    return status;
                }
            }
        });

    internal IO<Unit> Light(Option<(metal_environment Environment, IMTLTexture Radiance, IMTLTexture Filtered)> around)
        => Native.Call<Unit>(nameof(Light), (session, _) => {
            nint held = (nint)session;
            rhino_status status = Native.Sent<rhino_shading_environment, rhino_status>(around.Map(Row), row => HostNative.rhino_shading_environment_set((rhino_session*)held, _shading, row));
            GC.KeepAlive(around);
            return status;
        });

    private static rhino_shading_environment Row((metal_environment Environment, IMTLTexture Radiance, IMTLTexture Filtered) around) {
        rhino_shading_environment row = new() { radiance_texture = (void*)(nint)around.Radiance.Handle, filtered_texture = (void*)(nint)around.Filtered.Handle, white_nits = 100f };
        new Vector4(around.Environment.turn.X, around.Environment.turn.Y, around.Environment.turn.Z, around.Environment.turn.W).CopyTo(row.document_to_map_quaternion);
        around.Environment.gain.CopyTo(row.gain_rgb);
        return row;
    }

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(CommonObject value);

    // --- [VIEWS]

    internal IO<ShadingLease> Lease(Guid viewport)
        => Scopes.Acquired(
                Native.Call<(rhino_shading_view View, nint Lease)>(viewport, (session, opened) =>
                    HostNative.rhino_shading_lease_open(session, _shading, viewport, &opened->View, (rhino_shading_lease**)&opened->Lease)),
                static held => IO.lift(() => HostNative.rhino_shading_lease_close((rhino_shading_lease*)held.Lease)))
            .Map(static opened => new ShadingLease(opened.Lease, opened.View.viewport, opened.View.generation));
}

internal sealed unsafe class ShadingLease(nint lease, Guid viewport, ulong generation) {
    internal Guid Viewport { get; } = viewport;
    internal ulong Generation { get; } = generation;

    internal IO<Seq<rhino_shading_area>> Areas
        => IO.lift(() => Native.Rows<rhino_shading_area, rhino_shading_area>(Viewport, identity, rows => HostNative.rhino_shading_lease_areas((rhino_shading_lease*)lease, *rows)));

    internal IO<Unit> Read(System.Drawing.Point first, int spacing, IMTLTexture places, IMTLTexture steps)
        => IO.lift(() => Native.Value<Unit>(Viewport, _ => {
            rhino_shading_pixels wanted = new() {
                place_meters_rgba32float = (void*)(nint)places.Handle, step_meters_per_pixel_rgba16float = (void*)(nint)steps.Handle,
                first_pixel_x = (uint)first.X, first_pixel_y = (uint)first.Y, pixels_per_texel = (uint)spacing,
            };
            return HostNative.rhino_shading_lease_read((rhino_shading_lease*)lease, &wanted);
        }, places, steps));

    internal IO<Unit> Finish(Seq<uint> slots, material_texel mean, System.Drawing.Point first, int spacing, Seq<(IMTLTexture Texture, Seq<int> Floats)> maps)
        => IO.lift(() => Native.Value<Unit>(Viewport, _ => {
            material_texel texel = mean;
            nint mapped = (nint)(&texel);
            rhino_shading_map[] rows = [.. maps.Map(Row)];
            fixed (rhino_shading_map* shown = rows) {
                nint firstMap = (nint)shown;
                rhino_shading_finish[] finishes = [.. slots.Map(slot => new rhino_shading_finish {
                    mean_texel = (material_texel*)mapped, maps = (rhino_shading_map*)firstMap, map_count = (nuint)rows.Length, slot = slot,
                    first_pixel_x = (uint)first.X, first_pixel_y = (uint)first.Y, pixels_per_texel = (uint)spacing,
                })];
                fixed (rhino_shading_finish* each = finishes)
                    return HostNative.rhino_shading_lease_finish((rhino_shading_lease*)lease, each, (nuint)finishes.Length);
            }
        }, maps));

    private static rhino_shading_map Row((IMTLTexture Texture, Seq<int> Floats) map) {
        rhino_shading_map row = new() { texture = (void*)(nint)map.Texture.Handle };
        Span<byte> lanes = row.texel_float_of_lane;
        lanes.Fill(HostNative.rhino_shading_unused_lane);
        map.Floats.Map(static place => (byte)place).ToArray().CopyTo(lanes);
        return row;
    }
}
