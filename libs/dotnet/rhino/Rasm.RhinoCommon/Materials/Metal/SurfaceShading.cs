using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Interchange;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed record ShadedSurface(ReachedSurface Reached, TextureMapping Mapping, Transform ToMaterialMeters, bool Translucent);

[SupportedOSPlatform("macos")]
internal sealed unsafe class SurfaceShading {
    private readonly rhino_handle _shading;

    private SurfaceShading(rhino_handle shading) => _shading = shading;

    internal static IO<SurfaceShading> Open(RhinoDoc document, Func<rhino_shading_event, IO<Unit>> changed)
        => from scope in IO.env
           from handle in Native.Register<Func<rhino_shading_event, Fin<rhino_status>>>(document.RuntimeSerialNumber,
               raised => Session.Run(changed(raised).Scoped(Some(scope)), nameof(SurfaceShading)).Map(static _ => rhino_status.done),
               (session, context, handle) => NativeMethods.rhino_shading_register(session, document.RuntimeSerialNumber, rhino_shading_flags.none,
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
                    surfaces.Scan((Outer: 0, Face: 0), static (at, row) => (at.Outer + row.Reached.Placed.Within.Count, at.Face + row.Reached.Faces.Count)),
                    (row, at) => new rhino_shaded_surface {
                        object_to_material_meters = row.ToMaterialMeters,
                        faces = (ComponentIndex*)firstFace + at.Face,
                        face_count = (nuint)row.Reached.Faces.Count,
                        instances_outermost_first = (Guid*)firstOuter + at.Outer,
                        instance_count = (nuint)row.Reached.Placed.Within.Count,
                        texture_mapping = (ON_TextureMapping*)Native.ConstPointer(row.Mapping),
                        @object = row.Reached.Placed.Object.Id,
                        translucent = row.Translucent,
                    })];
                fixed (rhino_shaded_surface* first = rows) {
                    rhino_shading_edit edit = new() { surfaces = first, surface_count = (nuint)rows.Length, replaces_surfaces = true };
                    rhino_status status = NativeMethods.rhino_shading_edit_apply(session, _shading, &edit);
                    GC.KeepAlive(surfaces);
                    return status;
                }
            }
        });

    internal IO<Unit> Light(Option<(shading_light_environment Environment, shading_light Sun, IMTLTexture Radiance, IMTLTexture Filtered)> around)
        => Native.Call<Unit>(nameof(Light), (session, _) => {
            rhino_status status = Native.Sent(around.Map(Row), row => {
                rhino_shading_edit edit = new() { environment = row, replaces_environment = true };
                return NativeMethods.rhino_shading_edit_apply(session, _shading, &edit);
            });
            GC.KeepAlive(around);
            return status;
        });

    private static rhino_shading_environment Row((shading_light_environment Environment, shading_light Sun, IMTLTexture Radiance, IMTLTexture Filtered) around) {
        rhino_shading_environment row = new() { radiance_texture = (void*)(nint)around.Radiance.Handle, filtered_texture = (void*)(nint)around.Filtered.Handle, white_nits = (float)DynamicRange.Standard.WhiteLuminance };
        new Vector4(around.Environment.turn.X, around.Environment.turn.Y, around.Environment.turn.Z, around.Environment.turn.W).CopyTo(row.document_to_map_quaternion);
        around.Environment.gain.CopyTo(row.gain_rgb);
        around.Sun.center.CopyTo(row.direction_to_sun);
        (float.Pow(float.Sin(around.Sun.angular_radius), 2f) * around.Sun.radiance).CopyTo(row.sun_on_white_rgb);
        return row;
    }

    // --- [VIEWS]

    internal IO<ShadingSnapshot> Snapshot(Guid viewport)
        => Scopes.Acquired(
                Native.Call<(rhino_shading_view View, nint Snapshot)>(viewport, (session, opened) =>
                    NativeMethods.rhino_shading_snapshot_open(session, _shading, viewport, &opened->View, (rhino_shading_snapshot**)&opened->Snapshot)),
                static held => IO.lift(() => NativeMethods.rhino_shading_snapshot_close((rhino_shading_snapshot*)held.Snapshot)))
            .Map(static opened => new ShadingSnapshot(opened.Snapshot, opened.View.viewport, opened.View.generation));
}

[SupportedOSPlatform("macos")]
internal sealed unsafe class ShadingSnapshot(nint snapshot, Guid viewport, ulong generation) {
    internal Guid Viewport { get; } = viewport;
    internal ulong Generation { get; } = generation;

    internal IO<Option<Rectangle>> Read(Option<(System.Drawing.Point First, int Spacing, TextureLease Places, TextureLease Steps)> into = default)
        => IO.lift(() => Native.Sent(into.Map(static pixels => new rhino_shading_pixels {
            place_meters_rgba32float = (void*)(nint)pixels.Places.Texture.Handle, step_meters_per_pixel_rgba16float = (void*)(nint)pixels.Steps.Texture.Handle,
            first_pixel_x = (uint)pixels.First.X, first_pixel_y = (uint)pixels.First.Y, pixels_per_texel = (uint)pixels.Spacing,
        }), pixels => Native.Rows<rhino_shading_area, rhino_shading_area>(Viewport, identity,
                areas => NativeMethods.rhino_shading_snapshot_read((rhino_shading_snapshot*)snapshot, pixels, *areas), into))
            .MapFail(error => into.Iter(static held => ignore((held.Places.Detached(), held.Steps.Detached()))).Return(error))
            .Bind(areas => areas.Traverse(area => area.status.ToFin((Viewport, area.slot), area)).As())
            .Map(static areas => areas.Find(static area => area.visible_pixels > 0u)
                .Map(static area => new Rectangle((int)area.first_pixel_x, (int)area.first_pixel_y, (int)area.pixel_width, (int)area.pixel_height))));

    internal IO<Unit> Show(material_texel mean, System.Drawing.Point first, int spacing, Seq<(Seq<TextureLane> Lanes, TextureLease Lease)> maps, Vector2 heights, float depth)
        => IO.lift(() => Native.Value<Unit>(Viewport, _ => {
            material_texel texel = mean;
            rhino_shading_map[] rows = [.. maps.Map(Row)];
            fixed (rhino_shading_map* shown = rows) {
                rhino_shading_material material = new() {
                    mean_texel = &texel, maps = shown, map_count = (nuint)rows.Length,
                    least_height = heights.X, most_height = heights.Y, depth = depth,
                    first_pixel_x = (uint)first.X, first_pixel_y = (uint)first.Y, pixels_per_texel = (uint)spacing,
                };
                return NativeMethods.rhino_shading_snapshot_show((rhino_shading_snapshot*)snapshot, &material, 1);
            }
        }, maps)).OnMainThread;

    private static rhino_shading_map Row((Seq<TextureLane> Lanes, TextureLease Lease) map) {
        rhino_shading_map row = new() { texture = (void*)(nint)map.Lease.Detached().Handle };
        Span<byte> lanes = row.texel_float_of_lane;
        lanes.Fill(NativeMethods.rhino_shading_unused_lane);
        map.Lanes.Map(static lane => (byte)((int)lane.Property + lane.Index)).ToArray().CopyTo(lanes);
        return row;
    }
}
