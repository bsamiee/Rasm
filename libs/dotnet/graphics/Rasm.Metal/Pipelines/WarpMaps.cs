using System.ComponentModel;
using System.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WarpMaps {
    [Description("Strokes a pixel walks through itself. A plane of offsets holds a longer list")]
    private const int StrokesInChain = 64;

    private static readonly BoundRecord<KernelResource> s_moment = new(default, []);
    private static readonly Seq<PlaneRole> s_mixed = [
        PlaneRole.Roughness, PlaneRole.Alpha, PlaneRole.Mask, PlaneRole.Reactive, PlaneRole.Exposure, PlaneRole.DenoiseStrength, PlaneRole.GainMap,
    ];

    // --- [PICTURES]

    internal static Fin<Picture> Moved(Picture input, Warp warp, Option<PlaneRole> role = default, Option<PixelExtent> extent = default)
        => Chained(warp, input).Map(record => {
            warp_content content = role.Map(plane => plane.IsColor ? warp_content.color : s_mixed.Contains(plane) ? warp_content.averaged : warp_content.exact)
                .IfNone(() => input.Content is PixelContent.Values ? warp_content.averaged : warp_content.color);
            float absent = role == Some(PlaneRole.Depth) ? float.PositiveInfinity : 0f;
            return new KernelRun(KernelRecord.Kernel(ShaderFunction.ImagingWarp) with {
                Record = record,
                Reads = [KernelRows.Of(input.Cons(warp.Earlier), (bind, frame) => new Warp_frame { picture = bind(frame), absent = absent })],
                Constants = [((int)InternalMetalTypes.warp_constant_contents, (uint)content), Followed(warp)],
            }, new KernelOutput.Picture(extent) { Like = input }).Picture();
        });

    [Description("Draws an image a pass holds through a warp into another")]
    internal static IO<Unit> Drawn(CommandScope scope, MPSImage source, MPSImage destination, Warp warp)
        => from moved in IO.lift(from held in TextureLease.Lent(source.Texture)
                                 from extent in PixelExtent.Validated((int)destination.Width, (int)destination.Height)
                                 from picture in Moved(Picture.Of(held, new PixelContent.Values()), warp, extent: Some(extent))
                                 select picture)
           from drawn in scope.Drawn(moved, destination)
           select drawn;

    [Description("Places a warp reads, as shares of its source. Heights run upward for other programs, and downward and past the edges for a later chain")]
    internal static Fin<Picture> Places(Warp warp, Picture input, Option<ProceduralField.STMap> exchanged = default, Option<PixelExtent> extent = default)
        => Chained(warp, input, exchanged.Map(static map => map.Source)).Map(record => new KernelRun(KernelRecord.Kernel(ShaderFunction.ImagingWarpPlaces) with {
            Record = record,
            Reads = [KernelRows.Of(exchanged.Map(_ => new Warp_placement { moment = (uint)(warp.Moments.Count / 2), exchanged = 1u }).IfNone(default(Warp_placement)))],
            Constants = [Followed(warp)],
        }, new KernelOutput.Picture(extent) { Like = input }).Picture());

    private static (int Index, uint Value) Followed(Warp warp)
        => ((int)InternalMetalTypes.warp_constant_followed, (warp.Share.IsVarying || warp.Moments.Exists(static maps => maps.Exists(static map => map.Share.IsVarying))).Flag);

    // --- [CHAINS]

    private static Fin<BoundRecord<KernelResource>> Chained(Warp warp, Picture input, Option<PixelExtent> source = default)
        => from counted in Fault.Unless(warp.Moments.Count <= InternalMetalTypes.warp_most_moments, ImagingReason.Miscounted, warp.Moments.Count)
           from chains in warp.Moments.Traverse(maps => Within(maps, warp.Sampler, input).Bind(held => held.Traverse(map => Step(map, input)).As())
               .Map(static steps => s_moment.Followed(steps))).As()
           from record in BoundRecord.Of<Warp_sampling, KernelResource>(bind => new Warp_sampling {
               softened = warp.Softened.Map<metal_table_texture>(picture => bind(picture)).IfNone(default(metal_table_texture)),
               sampling = warp.Sampler.Sampling.Code, reach = warp.Sampler.Sampling.Reach, overshoot = 0.75f, across = warp.Sampler.Across, down = warp.Sampler.Down,
               share = warp.Share.Value, feather = warp.Seam, dispersion = warp.Dispersion, axis = warp.Fringe.Map(static lens => lens.Axis).IfNone(Vector2.Zero),
               fringe = warp.Fringe.Map(static lens => lens.Amount).IfNone(0f), fringe_power = warp.Fringe.Map(static lens => lens.Power).IfNone(0f), taps = (uint)warp.Taps,
               shutter = warp.Shutter.Parameters(), moments = (uint)warp.Moments.Count, frames = (uint)warp.Earlier.Count + 1u,
               region = source.Map(static held => new Sample_region { right = held.Width, bottom = held.Height }).IfNone(default(Sample_region)),
           }).Followed(chains).Following(warp.Share, static plane => plane, static (ref Warp_sampling held) => ref held.share, static (ref Warp_sampling held) => ref held.fields)
           select record;

    [Description("A chain the kernel can walk, the first maps of a longer one held as a picture of the places they reach")]
    private static Fin<Seq<WarpMap>> Within(Seq<WarpMap> maps, Sampler sampler, Picture input)
        => maps.Count <= InternalMetalTypes.warp_most_maps ? maps
            : Places(new Warp(maps.Take(InternalMetalTypes.warp_most_maps)) { Sampler = sampler }, input)
                .Bind(places => Within(new WarpMap.Places(places).Cons<WarpMap>(maps.Skip(InternalMetalTypes.warp_most_maps)), sampler, input));

    // --- [MAPS]

    private static Fin<BoundRecord<KernelResource>> Step(WarpMap map, Picture input) {
        return Stated().Bind(record => record.Following(
            map.Share, static plane => plane, static (ref Warp_map held) => ref held.share, static (ref Warp_map held) => ref held.fields));

        Fin<BoundRecord<KernelResource>> Stated()
            => map switch {
                WarpMap.Homography plane => Record(new Warp_homography { map = Of(warp_map_code.homography), matrix = plane.Matrix }),
                WarpMap.Faces { Planes: var planes } => Listed(warp_map_code.faces, planes.Map(static plane => new Warp_face { onto = plane.Onto, shown = plane.Taken })),
                WarpMap.Lens lens => Record(new Warp_lens { map = Of(warp_map_code.lens), output = lens.Output.Parameters(), input = lens.Input.Parameters(), turn = lens.Turn }),
                WarpMap.Places places => Read(places.Plane, warp_reading.places, places.Upward ? Matrix4x4.CreateScale(1f, -1f, 1f) with { M42 = 1f } : Matrix4x4.Identity),
                WarpMap.Offsets offsets => Read(offsets.Plane, warp_reading.offsets, offsets.Gain),
                WarpMap.Slopes slopes => Read(slopes.Height, warp_reading.slopes, new Matrix4x4(slopes.Gain) with { M33 = 0f }, slopes.Carried),
                WarpMap.Drawn { Shape: var shape, Seed: var seed, Time: var time } => shape switch {
                    RadialWarp radial => Record(new Warp_polar {
                        map = Of(warp_map_code.polar), center = radial.Center, held = radial.Held, radius = radial.Radius, turn = (float)radial.Turn.Radians, falloff = radial.Falloff,
                        arms = radial.Arms, arm_angle = (float)radial.ArmAngle.Radians, swell = radial.Swell, mirrors = (uint)radial.Mirrors,
                        mirror_angle = (float)radial.MirrorAngle.Radians, zoom = radial.Zoom, unrolling = radial.Unrolling switch {
                            PolarUnrolling.None => warp_unrolling.none,
                            PolarUnrolling.Disc => warp_unrolling.disc,
                            PolarUnrolling.Strip => warp_unrolling.strip,
                        },
                    }),
                    WaveWarp waves => Record(new Warp_waves {
                        map = Of(warp_map_code.waves), center = waves.Center, wavelength = new Vector2(waves.MinWavelength, waves.MaxWavelength),
                        amplitude = new Vector2(waves.MinAmplitude, waves.MaxAmplitude), amount = waves.Amount, direction = (float)waves.Direction.Radians,
                        spread = (float)waves.Spread.Radians, phase = (float)waves.Phase.Revolutions, decay = waves.Decay,
                        turn = waves.Ring.Map(static turn => (float)turn.Radians).IfNone(0f), radius = waves.Ring.Map(_ => (float)waves.Radius).IfNone(0f),
                        profile = (metal_wave_profile_code)waves.Profile, count = (uint)waves.Count, seed = seed.Parameters(),
                    }),
                    Turbulence noise => Fault.Unless(double.IsFinite(time), ImagingReason.Range, time)
                        .Bind(_ => Record(new Warp_turbulence { map = Of(warp_map_code.turbulence), noise = noise.Noise.At(time, seed), amount = noise.Amount })),
                    EdgeCurl edges => Record(new Warp_edges { map = Of(warp_map_code.edges), band = edges.Band, curl = edges.Curl, pinch = edges.Pinch }),
                    Liquify { Strokes: var strokes } => strokes.Count <= StrokesInChain
                        ? Listed(warp_map_code.strokes, strokes.Map(Stroke))
                        : Read(Brushwork(strokes, input), warp_reading.offsets, Matrix4x4.Identity),
                },
            };

        Warp_map Of(warp_map_code kind)
            => new() {
                kind = kind, share = map.Share.Value,
                across = map.Border.Map(static border => Edge(border.Across)).IfNone(warp_edge.open), down = map.Border.Map(static border => Edge(border.Down)).IfNone(warp_edge.open),
            };

        static warp_edge Edge(WrapMode mode) => mode switch {
            WrapMode.Black => warp_edge.black,
            WrapMode.Clamp => warp_edge.clamp,
            WrapMode.Periodic => warp_edge.periodic,
            WrapMode.Mirror => warp_edge.mirror,
        };

        static Fin<BoundRecord<KernelResource>> Record<T>(T record) where T : unmanaged => BoundRecord.Of<T, KernelResource>(record);

        Fin<BoundRecord<KernelResource>> Listed<T>(warp_map_code kind, Seq<T> rows) where T : unmanaged
            => Fault.Unless(rows.Count <= InternalMetalTypes.warp_most_rows, ImagingReason.Miscounted, (kind, rows.Count))
                .Map(_ => BoundRecord.Of<Warp_rows, KernelResource>(new Warp_rows { map = Of(kind), count = (uint)rows.Count }).Joined<T>([.. rows]));

        Fin<BoundRecord<KernelResource>> Read(Picture plane, warp_reading reading, Matrix4x4 gain, float carried = 0f)
            => BoundRecord.Of<Warp_picture, KernelResource>(bind => new Warp_picture {
                map = Of(warp_map_code.picture), reading = reading, plane = bind(plane), gain = gain, sampling = Sampling.Linear.Code, reach = Sampling.Linear.Reach, carried = carried,
            });
    }

    // --- [STROKES]

    private static Warp_stroke Stroke(LiquifyStroke stroke)
        => new() {
            center = stroke.Center, travel = stroke.Travel, radius = stroke.Radius, pressure = stroke.Pressure, turn = (float)stroke.Turn.Radians, falloff = stroke.Falloff,
            restored = stroke.Restored, frozen = stroke.Frozen, resting = stroke.Resting,
        };

    internal static Picture Brushwork(Seq<LiquifyStroke> strokes, Picture input) => new Picture.Filtered(input, new ImageFilter.Brushwork(strokes));

    internal static unsafe IO<Unit> Brushed(Target target, Seq<LiquifyStroke> strokes)
        => target.Scope.Record(nameof(Planners.imaging_warp_strokes_plan), pins => new Warp_brushing {
            work = new Warp_brushwork { count = (uint)strokes.Count }, strokes = pins.Of<Warp_stroke>(strokes.Map(Stroke).ToArray()),
        }, (warp_strokes_role.offsets, target.Destination));
}
