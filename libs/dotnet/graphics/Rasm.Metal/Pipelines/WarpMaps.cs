using System.Buffers.Binary;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WarpMaps {
    [Description("Strokes a pixel walks through itself. A plane of offsets holds a longer list")]
    private const int StrokesInChain = 64;

    private static readonly BoundRecord s_moment = new(default, []);
    private static readonly Seq<PlaneRole> s_mixed = [
        PlaneRole.Roughness, PlaneRole.Alpha, PlaneRole.Mask, PlaneRole.Reactive, PlaneRole.Exposure, PlaneRole.DenoiseStrength, PlaneRole.GainMap,
    ];

    // --- [PICTURES]

    [Description("A part of a picture that more maps move than one chain holds, as two pictures. A whole one reads the places of the first maps, which a part does not hold")]
    internal static Option<Picture> Parted(Picture.Warped pass)
        => Some(pass.Warp).Filter(static warp => warp.Window.IsSome && warp.Moments.Exists(static maps => maps.Count > InternalMetalTypes.imaging_warp_most_maps))
            .Map(static warp => warp.Parted(InternalMetalTypes.imaging_warp_most_maps))
            .Map(Picture (warps) => new Picture.Warped(new Picture.Warped(pass.Input, warps.First) { Role = pass.Role }, warps.Then) { Role = pass.Role });

    internal static Fin<Work> Moved(Picture.Warped pass)
        => Chained(pass.Warp, pass.Input).Map(record => {
            imaging_warp_content content = pass.Role.Map(plane => plane.IsColor ? imaging_warp_content.color : s_mixed.Exists(mixed => mixed == plane) ? imaging_warp_content.averaged : imaging_warp_content.exact)
                .IfNone(() => pass.Input.Content is PixelContent.Values ? imaging_warp_content.averaged : imaging_warp_content.color);
            float absent = pass.Role == Some(PlaneRole.Depth) ? float.PositiveInfinity : 0f;
            BoundRecord frames = BoundRecord.Stacked(pass.Input.Cons(pass.Warp.Earlier).Map(frame => BoundRecord.Of<imaging_warp_frame>(bind => new imaging_warp_frame { picture = bind(frame), absent = absent })));
            return Work.Operation((Record: record, Frames: frames, Content: content, pass.Warp.Window), pass.Input, static (held, size, textures) =>
                (Named(held.Record, textures), Named(held.Frames, textures)).Apply((moments, pictures) => Stated(moments, held.Window, size, imaging_warp_role.plane, default, pictures, [held.Content]) with {
                    Reached = (held.Record.Handles + held.Frames.Handles).Map(static handle => new PlannedSource(handle.Source)).Strict(),
                }).As());
        });

    [Description("Draws an image a pass holds through a warp into another")]
    internal static IO<Unit> Drawn(CommandScope scope, MPSImage source, MPSImage destination, Warp warp)
        => from stated in IO.lift(from record in Chained(warp, new Picture.Frame())
                                  from size in source.Dimensions
                                  from extent in destination.Dimensions
                                  let frame = MemoryMarshal.AsBytes<imaging_warp_frame>([new() { picture = new shading_texture_table { handle = source.Texture.GpuResourceId.Impl } }]).ToArray()
                                  select (Extent: extent, Operation: Stated(record.Bytes, None, size, imaging_warp_role.plane, default, frame, [imaging_warp_content.averaged]) with { Reached = [source] }))
           from drawn in scope.Record(stated.Operation, stated.Extent, destination)
           select unit;

    [Description("Places a warp reads, as shares of its source and with heights upward, for other programs")]
    internal static Fin<Work> Places(ProceduralField.STMap map, PixelExtent extent)
        => Chained(map.Warp, new Picture.Frame(), Some(map.Source))
            .Map(record => Traced((Record: record, Source: Some(map.Source), Placement: new imaging_warp_placement { moment = (uint)(map.Warp.Moments.Count / 2), exchanged = 1u }), extent));

    [Description("Places a chain reads, downward and past the edges, for a later one")]
    internal static Fin<Work> Traced(Picture input, Warp warp)
        => Chained(warp, input).Map(record => Traced((Record: record, Source: Option<PixelExtent>.None, Placement: default(imaging_warp_placement)), input));

    private static Work Traced((BoundRecord Record, Option<PixelExtent> Source, imaging_warp_placement Placement) places, WorkSize over)
        => Work.Operation(places, over, static (held, size, textures) => Named(held.Record, textures)
            .Map(moments => Stated(moments, None, held.Source.IfNone(size), imaging_warp_role.places, held.Placement) with { Reached = held.Record.Handles.Map(static handle => new PlannedSource(handle.Source)).Strict() }));

    [Description("How far a pixel reads through maps, which the numbers of the chain bound before any picture stands")]
    internal static Fin<EffectReach> Reach(ProceduralField.STMap map, PixelExtent whole)
        => Chained(map.Warp, new Picture.Frame(), Some(map.Source)).Bind(record => Stated(record.Bytes, None, map.Source, imaging_warp_role.places, default).Reach(whole, map.GetType()));

    // --- [CHAINS]

    [Description("The operation over a record with the handles of its pictures in place. A part of a picture states where it lies in the whole, at the size its plane has there")]
    private static unsafe PlannedOperation Stated(
        ReadOnlyMemory<byte> record, Option<(PixelExtent Extent, Rectangle Part)> window, PixelExtent source, imaging_warp_role written, imaging_warp_placement placement, ReadOnlyMemory<byte> frames = default,
        params imaging_warp_content[] contents) {
        (Point origin, Point whole) = window.Map(held => {
            Vector2 scale = source.Point(Vector2.One) / new Vector2(held.Part.Width, held.Part.Height);
            return (Rounded(new Vector2(held.Part.X, held.Part.Y) * scale), Rounded(held.Extent.Point(Vector2.One) * scale));
        }).IfNone((Point.Empty, new Point(source.Width, source.Height)));
        imaging_warp_sampling sampling = MemoryMarshal.Read<imaging_warp_sampling>(record.Span) with {
            region = new shading_sample_region { left = -origin.X, top = -origin.Y, right = whole.X - origin.X, bottom = whole.Y - origin.Y },
            origin = origin.Parameters(),
            whole = window.IsSome ? whole.Parameters() : default,
        };
        return PlannedOperation.Of(nameof(NativeMethods.imaging_warp_plan), pins => new imaging_warp {
            sampling = sampling, moments = pins.Of(record[sizeof(imaging_warp_sampling)..]), bytes = (nuint)(record.Length - sizeof(imaging_warp_sampling)),
            frames = (imaging_warp_frame*)pins.Of(frames), frame_count = (nuint)(frames.Length / sizeof(imaging_warp_frame)), contents = pins.Of<imaging_warp_content>(contents), plane_count = (nuint)contents.Length, placement = placement,
        }, written);

        static Point Rounded(Vector2 at) => new((int)float.Round(at.X, MidpointRounding.ToEven), (int)float.Round(at.Y, MidpointRounding.ToEven));
    }

    [Description("The bytes of a record with the handle of each texture where the record names its picture")]
    private static Fin<ReadOnlyMemory<byte>> Named(BoundRecord record, Func<Picture, Fin<IMTLTexture>> textures)
        => record.Handles.TraverseM(Fin<(int Offset, ulong Handle)> (handle) => handle.Source is Picture picture ? textures(picture).Map(texture => (handle.Offset, texture.GpuResourceId.Impl)) : Fault.Of(ImagingReason.Unsupported, handle.Source.GetType()))
            .As().Map(ReadOnlyMemory<byte> (named) => {
                byte[] bytes = record.Bytes.ToArray();
                ignore(named.Iter(row => BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(row.Offset), row.Handle)));
                return bytes;
            });

    private static Fin<BoundRecord> Chained(Warp warp, Picture input, Option<PixelExtent> source = default)
        => from chains in warp.Moments.Traverse(maps => Within(maps, warp.Sampler, input).Traverse(map => Step(map, input, warp.Window.Map(static held => held.Extent) || source)).As()
               .Map(static steps => s_moment.Followed(steps))).As()
           from record in BoundRecord.Of(bind => new imaging_warp_sampling {
               softened = warp.Softened.Map<shading_texture_table>(picture => bind(picture)).IfNone(default(shading_texture_table)),
               sampling = warp.Sampler.Sampling, reach = warp.Sampler.Sampling.Reach, overshoot = 0.75f, across = warp.Sampler.Across, down = warp.Sampler.Down, sides = warp.Sides,
               share = warp.Share.Value, feather = warp.Seam, dispersion = warp.Dispersion, axis = warp.Fringe.Map(static lens => lens.Axis).IfNone(Vector2.Zero),
               fringe = warp.Fringe.Map(static lens => lens.Amount).IfNone(0f), fringe_power = warp.Fringe.Map(static lens => lens.Power).IfNone(0f), taps = (uint)warp.Taps,
               shutter = warp.Shutter.Parameters(), moments = (uint)warp.Moments.Count, frames = (uint)warp.Earlier.Count + 1u,
           }).Followed(chains).Following(warp.Share, static (ref imaging_warp_sampling held) => ref held.share, static (ref imaging_warp_sampling held) => ref held.fields)
           select record;

    [Description("A chain the kernel can walk, the first maps of a longer one held as a picture of the places they reach")]
    private static Seq<WarpMap> Within(Seq<WarpMap> maps, Sampler sampler, Picture input)
        => maps.Count <= InternalMetalTypes.imaging_warp_most_maps ? maps
            : Within(new WarpMap.Places(new Picture.Filtered(input, new ImageFilter.Traced(new Warp(maps.Take(InternalMetalTypes.imaging_warp_most_maps)) { Sampler = sampler })))
                .Cons<WarpMap>(maps.Skip(InternalMetalTypes.imaging_warp_most_maps)), sampler, input);

    // --- [MAPS]

    private static Fin<BoundRecord> Step(WarpMap map, Picture input, Option<PixelExtent> canvas) {
        return Stated().Bind(record => record.Following(
            map.Share, static (ref imaging_warp_map held) => ref held.share, static (ref imaging_warp_map held) => ref held.fields));

        Fin<BoundRecord> Stated()
            => map switch {
                WarpMap.Homography plane => Record(new imaging_warp_homography { map = Of(imaging_warp_map_kind.homography), matrix = plane.Matrix }),
                WarpMap.Faces { Planes: var planes } => Listed(imaging_warp_map_kind.faces, planes.Map(static plane => new imaging_warp_face { onto = plane.Onto, shown = plane.Taken })),
                WarpMap.Lens lens => Record(new imaging_warp_lens { map = Of(imaging_warp_map_kind.lens), output = lens.Output.Parameters(), input = lens.Input.Parameters(), turn = lens.Turn }),
                WarpMap.Places places => Read(places, imaging_warp_reading.places, places.Upward ? Matrix4x4.CreateScale(1f, -1f, 1f) with { M42 = 1f } : Matrix4x4.Identity),
                WarpMap.Offsets offsets => Read(offsets, imaging_warp_reading.offsets, offsets.Gain, offsets.Sampling),
                WarpMap.Slopes slopes => Read(slopes, imaging_warp_reading.slopes, new Matrix4x4(slopes.Gain) with { M33 = 0f }, carried: slopes.Carried),
                WarpMap.Motion motion => BoundRecord.Of(bind => new imaging_warp_motion {
                    map = Of(imaging_warp_map_kind.motion), seconds = motion.Seconds, plane = bind(motion.Plane), field = motion.Field, farthest = motion.Farthest.IfNone(Vector2.Zero),
                }),
                WarpMap.Lattice lattice => Bent(lattice).Bind(plane => Read(plane, imaging_warp_reading.lattice, Matrix4x4.Identity)),
                WarpMap.Landings mesh => Landed(mesh).Bind(plane => Read(plane, imaging_warp_reading.landings, Matrix4x4.Identity)),
                WarpMap.Drawn { Shape: var shape, Seed: var seed, Time: var time } => shape switch {
                    RadialWarp radial => Record(new imaging_warp_polar {
                        map = Of(imaging_warp_map_kind.polar), center = radial.Center, held = radial.Held, radius = radial.Radius, turn = (float)radial.Turn.Radians, falloff = radial.Falloff,
                        arms = radial.Arms, arm_angle = (float)radial.ArmAngle.Radians, swell = radial.Swell, mirrors = (uint)radial.Mirrors, mirror_angle = (float)radial.MirrorAngle.Radians,
                        zoom = radial.Zoom, power = radial.Power, spiral = (float)radial.Spiral.Radians, repeat = radial.Repeat, unrolling = radial.Unrolling,
                    }),
                    WaveWarp waves => Record(new imaging_warp_waves {
                        map = Of(imaging_warp_map_kind.waves), center = waves.Center, wavelength = new Vector2(waves.MinWavelength, waves.MaxWavelength),
                        amplitude = new Vector2(waves.MinAmplitude, waves.MaxAmplitude), amount = waves.Amount, direction = (float)waves.Direction.Radians,
                        spread = (float)waves.Spread.Radians, phase = (float)waves.Phase.Revolutions, decay = waves.Decay,
                        turn = waves.Ring.Map(static turn => (float)turn.Radians).IfNone(0f), radius = waves.Ring.Map(_ => (float)waves.Radius).IfNone(0f),
                        profile = (shading_wave_profile)waves.Profile, count = (uint)waves.Count, seed = seed.Parameters(),
                    }),
                    RippleWarp { Touches: var touches } => Listed(imaging_warp_map_kind.ripples, touches.Map(touch => new imaging_warp_ripple {
                        center = touch.Center, age = (float)(time - touch.At.TotalSeconds), amplitude = touch.Amplitude, frequency = float.Tau / touch.Wavelength, speed = touch.Speed, decay = touch.Decay,
                    })),
                    PoleWarp { Poles: var poles } => Listed(imaging_warp_map_kind.poles, poles.Map(static pole => new imaging_warp_pole {
                        center = pole.Center, strength = pole.Strength, circulation = pole.Circulation, exponent = pole.Exponent, core = pole.Core,
                    })),
                    Turbulence noise => Fault.Unless(double.IsFinite(time), ImagingReason.Range, time)
                        .Bind(_ => Record(new imaging_warp_turbulence { map = Of(imaging_warp_map_kind.turbulence), noise = noise.Noise.At(time, seed), amount = noise.Amount })),
                    EdgeCurl edges => Record(new imaging_warp_edges { map = Of(imaging_warp_map_kind.edges), band = edges.Band, curl = edges.Curl, pinch = edges.Pinch }),
                    Liquify { Strokes: var strokes } => strokes.Count <= StrokesInChain
                        ? Listed(imaging_warp_map_kind.strokes, strokes.Map(Stroke))
                        : Read(new WarpMap.Offsets(new Picture.Filtered(input, new ImageFilter.Brushwork(strokes) { Canvas = canvas }), Matrix4x4.Identity) { Farthest = canvas.Map(size => Farthest(strokes, size)) },
                            imaging_warp_reading.offsets, Matrix4x4.Identity),
                },
            };

        imaging_warp_map Of(imaging_warp_map_kind kind)
            => new() {
                kind = kind, share = map.Share.Value,
                across = map.Border.Map(static border => Edge(border.Across)).IfNone(imaging_warp_edge.open), down = map.Border.Map(static border => Edge(border.Down)).IfNone(imaging_warp_edge.open),
            };

        static imaging_warp_edge Edge(WrapMode mode) => mode switch {
            WrapMode.Black => imaging_warp_edge.black,
            WrapMode.Clamp => imaging_warp_edge.clamp,
            WrapMode.Periodic => imaging_warp_edge.periodic,
            WrapMode.Mirror => imaging_warp_edge.mirror,
        };

        static Fin<BoundRecord> Record<T>(T record) where T : unmanaged => BoundRecord.Of<T>(record);

        Fin<BoundRecord> Listed<T>(imaging_warp_map_kind kind, Seq<T> rows) where T : unmanaged
            => Fault.Unless(rows.Count <= InternalMetalTypes.imaging_warp_most_rows, ImagingReason.Miscounted, (kind, rows.Count))
                .Map(_ => BoundRecord.Of(new imaging_warp_rows { map = Of(kind), count = (uint)rows.Count }).Joined<T>([.. rows]));

        Fin<BoundRecord> Read(WarpMap.Pictured picture, imaging_warp_reading reading, Matrix4x4 gain, Option<Sampling> sampling = default, float carried = 0f)
            => BoundRecord.Of(bind => new imaging_warp_picture {
                map = Of(imaging_warp_map_kind.picture), reading = reading, plane = bind(picture.Plane), gain = gain, farthest = picture.Farthest.IfNone(Vector2.Zero),
                sampling = sampling.IfNone(Sampling.Linear), reach = sampling.IfNone(Sampling.Linear).Reach, carried = carried,
            });

        Fin<WarpMap.Pictured> Bent(WarpMap.Lattice lattice) {
            const float Overshoot = 1.25f * 1.25f;
            (int columns, int rows) = (lattice.Columns, lattice.Columns < 2 ? 0 : lattice.Points.Count / lattice.Columns);
            return from ruled in Fault.Unless(rows > 1 && rows * columns == lattice.Points.Count, ImagingReason.Miscounted, (lattice.Columns, lattice.Points.Count))
                   from plane in Picture.Table([.. lattice.Points.Map(static point => new Vector4(point, 0f, 1f))], columns)
                   let strayed = lattice.Points.Map((point, index) => Vector2.Abs(point - new Vector2((index % columns) / (columns - 1f), (index / columns) / (rows - 1f)))).Fold(Vector2.Zero, Vector2.Max)
                   select (WarpMap.Pictured)new WarpMap.Places(plane) { Farthest = InShortSides(Overshoot * strayed) };
        }

        unsafe Fin<WarpMap.Pictured> Landed(WarpMap.Landings mesh) {
            int rows = mesh.Columns < 2 ? 0 : mesh.Crossings.Count / mesh.Columns;
            return Fault.Unless(rows > 1 && rows * mesh.Columns == mesh.Crossings.Count, ImagingReason.Miscounted, (mesh.Columns, mesh.Crossings.Count)).Bind(_ => {
                Vector4[] plane = new Vector4[mesh.Columns * (2 * rows - 1)];
                fixed (Vector4* nodes = mesh.Crossings.ToArray(), written = plane) {
                    imaging_warp_mesh stated = new() { nodes = (Vector128<float>*)nodes, columns = (uint)mesh.Columns, rows = (uint)rows };
                    Vector2 farthest = NativeMethods.imaging_warp_mesh_plane(&stated, (Vector128<float>*)written);
                    return Picture.Table(plane, mesh.Columns).Map(WarpMap.Pictured (table) => new WarpMap.Places(table) { Farthest = InShortSides(farthest) });
                }
            });
        }

        Option<Vector2> InShortSides(Vector2 shares) => canvas.Map(size => shares * size.Point(Vector2.One) / size.ShortSide);
    }

    // --- [STROKES]

    private static imaging_warp_stroke Stroke(LiquifyStroke stroke)
        => new() {
            center = stroke.Center, travel = stroke.Travel, radius = stroke.Radius, pressure = stroke.Pressure, turn = (float)stroke.Turn.Radians, falloff = stroke.Falloff,
            restored = stroke.Restored, frozen = stroke.Frozen, resting = stroke.Resting,
        };

    private static unsafe imaging_warp_brushing Brushing(Seq<LiquifyStroke> strokes, PixelExtent canvas, PinnedMemory pins)
        => new() { work = new imaging_warp_brushwork { width = (uint)canvas.Width, height = (uint)canvas.Height, count = (uint)strokes.Count }, strokes = pins.Of<imaging_warp_stroke>(strokes.Map(Stroke).ToArray()) };

    private static unsafe Vector2 Farthest(Seq<LiquifyStroke> strokes, PixelExtent canvas) {
        using PinnedMemory pins = new();
        imaging_warp_brushing stated = Brushing(strokes, canvas, pins);
        return NativeMethods.imaging_warp_strokes_farthest(&stated);
    }

    [Description("Strokes as a plane of moves. Over a whole picture a part of which is drawn it is as fine as the finest brush asks, and else as large as the picture")]
    internal static Fin<PlannedOperation> Brushed(ImageFilter.Brushwork brushwork, PixelExtent size) {
        PixelExtent canvas = brushwork.Canvas.IfNone(size);
        return brushwork.Canvas.Match(Some: whole => Fine(brushwork.Strokes, whole), None: () => size).Map(plane => PlannedOperation.Of(
            nameof(NativeMethods.imaging_warp_strokes_plan), pins => Brushing(brushwork.Strokes, canvas, pins), imaging_warp_strokes_role.offsets) with { Size = plane, Resizes = true });
    }

    private static unsafe Fin<PixelExtent> Fine(Seq<LiquifyStroke> strokes, PixelExtent canvas) {
        using PinnedMemory pins = new();
        imaging_warp_brushing stated = Brushing(strokes, canvas, pins);
        float share = NativeMethods.imaging_warp_strokes_detail(&stated) / canvas.ShortSide;
        return PixelExtent.Validated((int)float.Ceiling(canvas.Width * share), (int)float.Ceiling(canvas.Height * share));
    }
}
