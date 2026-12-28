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
        => Some(pass.Warp).Filter(static warp => warp.Window.IsSome && warp.Moments.Exists(static maps => maps.Count > InternalMetalTypes.warp_most_maps))
            .Map(static warp => warp.Parted(InternalMetalTypes.warp_most_maps))
            .Map(Picture (warps) => new Picture.Warped(new Picture.Warped(pass.Input, warps.First) { Role = pass.Role }, warps.Then) { Role = pass.Role });

    internal static Fin<Work> Moved(Picture.Warped pass)
        => Chained(pass.Warp, pass.Input).Map(record => {
            warp_content content = pass.Role.Map(plane => plane.IsColor ? warp_content.color : s_mixed.Exists(mixed => mixed == plane) ? warp_content.averaged : warp_content.exact)
                .IfNone(() => pass.Input.Content is PixelContent.Values ? warp_content.averaged : warp_content.color);
            float absent = pass.Role == Some(PlaneRole.Depth) ? float.PositiveInfinity : 0f;
            BoundRecord frames = BoundRecord.Stacked(pass.Input.Cons(pass.Warp.Earlier).Map(frame => BoundRecord.Of<Warp_frame>(bind => new Warp_frame { picture = bind(frame), absent = absent })));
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
                                  let frame = MemoryMarshal.AsBytes<Warp_frame>([new() { picture = new metal_table_texture { handle = source.Texture.GpuResourceId.Impl } }]).ToArray()
                                  select (Extent: extent, Operation: Stated(record.Bytes, None, size, imaging_warp_role.plane, default, frame, [warp_content.averaged]) with { Reached = [source] }))
           from drawn in scope.Record(stated.Operation, stated.Extent, destination)
           select unit;

    [Description("Places a warp reads, as shares of its source and with heights upward, for other programs")]
    internal static Fin<Work> Places(ProceduralField.STMap map, PixelExtent extent)
        => Chained(map.Warp, new Picture.Frame(), Some(map.Source))
            .Map(record => Traced((Record: record, Source: Some(map.Source), Placement: new Warp_placement { moment = (uint)(map.Warp.Moments.Count / 2), exchanged = 1u }), extent));

    [Description("Places a chain reads, downward and past the edges, for a later one")]
    internal static Fin<Work> Traced(Picture input, Warp warp)
        => Chained(warp, input).Map(record => Traced((Record: record, Source: Option<PixelExtent>.None, Placement: default(Warp_placement)), input));

    private static Work Traced((BoundRecord Record, Option<PixelExtent> Source, Warp_placement Placement) places, WorkSize over)
        => Work.Operation(places, over, static (held, size, textures) => Named(held.Record, textures)
            .Map(moments => Stated(moments, None, held.Source.IfNone(size), imaging_warp_role.places, held.Placement) with { Reached = held.Record.Handles.Map(static handle => new PlannedSource(handle.Source)).Strict() }));

    [Description("How far a pixel reads through maps, which the numbers of the chain bound before any picture stands")]
    internal static Fin<EffectReach> Reach(ProceduralField.STMap map, PixelExtent whole)
        => Chained(map.Warp, new Picture.Frame(), Some(map.Source)).Bind(record => Stated(record.Bytes, None, map.Source, imaging_warp_role.places, default).Reach(whole, map.GetType()));

    // --- [CHAINS]

    [Description("The operation over a record with the handles of its pictures in place. A part of a picture states where it lies in the whole, at the size its plane has there")]
    private static unsafe PlannedOperation Stated(
        ReadOnlyMemory<byte> record, Option<(PixelExtent Extent, Rectangle Part)> window, PixelExtent source, imaging_warp_role written, Warp_placement placement, ReadOnlyMemory<byte> frames = default,
        params warp_content[] contents) {
        (Point origin, Point whole) = window.Map(held => {
            Vector2 scale = source.Point(Vector2.One) / new Vector2(held.Part.Width, held.Part.Height);
            return (Rounded(new Vector2(held.Part.X, held.Part.Y) * scale), Rounded(held.Extent.Point(Vector2.One) * scale));
        }).IfNone((Point.Empty, new Point(source.Width, source.Height)));
        Warp_sampling sampling = MemoryMarshal.Read<Warp_sampling>(record.Span) with {
            region = new Sample_region { left = -origin.X, top = -origin.Y, right = whole.X - origin.X, bottom = whole.Y - origin.Y },
            origin = origin.Parameters(),
            whole = window.IsSome ? whole.Parameters() : default,
        };
        return PlannedOperation.Of(nameof(NativeMethods.imaging_warp_plan), pins => new imaging_warp {
            sampling = sampling, moments = pins.Of(record[sizeof(Warp_sampling)..]), bytes = (nuint)(record.Length - sizeof(Warp_sampling)),
            frames = (Warp_frame*)pins.Of(frames), frame_count = (nuint)(frames.Length / sizeof(Warp_frame)), contents = pins.Of<warp_content>(contents), plane_count = (nuint)contents.Length, placement = placement,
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
           from record in BoundRecord.Of(bind => new Warp_sampling {
               softened = warp.Softened.Map<metal_table_texture>(picture => bind(picture)).IfNone(default(metal_table_texture)),
               sampling = warp.Sampler.Sampling, reach = warp.Sampler.Sampling.Reach, overshoot = 0.75f, across = warp.Sampler.Across, down = warp.Sampler.Down, sides = warp.Sides,
               share = warp.Share.Value, feather = warp.Seam, dispersion = warp.Dispersion, axis = warp.Fringe.Map(static lens => lens.Axis).IfNone(Vector2.Zero),
               fringe = warp.Fringe.Map(static lens => lens.Amount).IfNone(0f), fringe_power = warp.Fringe.Map(static lens => lens.Power).IfNone(0f), taps = (uint)warp.Taps,
               shutter = warp.Shutter.Parameters(), moments = (uint)warp.Moments.Count, frames = (uint)warp.Earlier.Count + 1u,
           }).Followed(chains).Following(warp.Share, static (ref Warp_sampling held) => ref held.share, static (ref Warp_sampling held) => ref held.fields)
           select record;

    [Description("A chain the kernel can walk, the first maps of a longer one held as a picture of the places they reach")]
    private static Seq<WarpMap> Within(Seq<WarpMap> maps, Sampler sampler, Picture input)
        => maps.Count <= InternalMetalTypes.warp_most_maps ? maps
            : Within(new WarpMap.Places(new Picture.Filtered(input, new ImageFilter.Traced(new Warp(maps.Take(InternalMetalTypes.warp_most_maps)) { Sampler = sampler })))
                .Cons<WarpMap>(maps.Skip(InternalMetalTypes.warp_most_maps)), sampler, input);

    // --- [MAPS]

    private static Fin<BoundRecord> Step(WarpMap map, Picture input, Option<PixelExtent> canvas) {
        return Stated().Bind(record => record.Following(
            map.Share, static (ref Warp_map held) => ref held.share, static (ref Warp_map held) => ref held.fields));

        Fin<BoundRecord> Stated()
            => map switch {
                WarpMap.Homography plane => Record(new Warp_homography { map = Of(warp_map_code.homography), matrix = plane.Matrix }),
                WarpMap.Faces { Planes: var planes } => Listed(warp_map_code.faces, planes.Map(static plane => new Warp_face { onto = plane.Onto, shown = plane.Taken })),
                WarpMap.Lens lens => Record(new Warp_lens { map = Of(warp_map_code.lens), output = lens.Output.Parameters(), input = lens.Input.Parameters(), turn = lens.Turn }),
                WarpMap.Places places => Read(places, warp_reading.places, places.Upward ? Matrix4x4.CreateScale(1f, -1f, 1f) with { M42 = 1f } : Matrix4x4.Identity),
                WarpMap.Offsets offsets => Read(offsets, warp_reading.offsets, offsets.Gain, offsets.Sampling),
                WarpMap.Slopes slopes => Read(slopes, warp_reading.slopes, new Matrix4x4(slopes.Gain) with { M33 = 0f }, carried: slopes.Carried),
                WarpMap.Motion motion => BoundRecord.Of(bind => new Warp_motion {
                    map = Of(warp_map_code.motion), seconds = motion.Seconds, plane = bind(motion.Plane), field = motion.Field, farthest = motion.Farthest.IfNone(Vector2.Zero),
                }),
                WarpMap.Lattice lattice => Bent(lattice).Bind(plane => Read(plane, warp_reading.lattice, Matrix4x4.Identity)),
                WarpMap.Landings mesh => Landed(mesh).Bind(plane => Read(plane, warp_reading.landings, Matrix4x4.Identity)),
                WarpMap.Drawn { Shape: var shape, Seed: var seed, Time: var time } => shape switch {
                    RadialWarp radial => Record(new Warp_polar {
                        map = Of(warp_map_code.polar), center = radial.Center, held = radial.Held, radius = radial.Radius, turn = (float)radial.Turn.Radians, falloff = radial.Falloff,
                        arms = radial.Arms, arm_angle = (float)radial.ArmAngle.Radians, swell = radial.Swell, mirrors = (uint)radial.Mirrors, mirror_angle = (float)radial.MirrorAngle.Radians,
                        zoom = radial.Zoom, power = radial.Power, spiral = (float)radial.Spiral.Radians, repeat = radial.Repeat, unrolling = radial.Unrolling,
                    }),
                    WaveWarp waves => Record(new Warp_waves {
                        map = Of(warp_map_code.waves), center = waves.Center, wavelength = new Vector2(waves.MinWavelength, waves.MaxWavelength),
                        amplitude = new Vector2(waves.MinAmplitude, waves.MaxAmplitude), amount = waves.Amount, direction = (float)waves.Direction.Radians,
                        spread = (float)waves.Spread.Radians, phase = (float)waves.Phase.Revolutions, decay = waves.Decay,
                        turn = waves.Ring.Map(static turn => (float)turn.Radians).IfNone(0f), radius = waves.Ring.Map(_ => (float)waves.Radius).IfNone(0f),
                        profile = (metal_wave_profile_code)waves.Profile, count = (uint)waves.Count, seed = seed.Parameters(),
                    }),
                    RippleWarp { Touches: var touches } => Listed(warp_map_code.ripples, touches.Map(touch => new Warp_ripple {
                        center = touch.Center, age = (float)(time - touch.At.TotalSeconds), amplitude = touch.Amplitude, frequency = float.Tau / touch.Wavelength, speed = touch.Speed, decay = touch.Decay,
                    })),
                    PoleWarp { Poles: var poles } => Listed(warp_map_code.poles, poles.Map(static pole => new Warp_pole {
                        center = pole.Center, strength = pole.Strength, circulation = pole.Circulation, exponent = pole.Exponent, core = pole.Core,
                    })),
                    Turbulence noise => Fault.Unless(double.IsFinite(time), ImagingReason.Range, time)
                        .Bind(_ => Record(new Warp_turbulence { map = Of(warp_map_code.turbulence), noise = noise.Noise.At(time, seed), amount = noise.Amount })),
                    EdgeCurl edges => Record(new Warp_edges { map = Of(warp_map_code.edges), band = edges.Band, curl = edges.Curl, pinch = edges.Pinch }),
                    Liquify { Strokes: var strokes } => strokes.Count <= StrokesInChain
                        ? Listed(warp_map_code.strokes, strokes.Map(Stroke))
                        : Read(new WarpMap.Offsets(new Picture.Filtered(input, new ImageFilter.Brushwork(strokes) { Canvas = canvas }), Matrix4x4.Identity) { Farthest = canvas.Map(size => Farthest(strokes, size)) },
                            warp_reading.offsets, Matrix4x4.Identity),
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

        static Fin<BoundRecord> Record<T>(T record) where T : unmanaged => BoundRecord.Of<T>(record);

        Fin<BoundRecord> Listed<T>(warp_map_code kind, Seq<T> rows) where T : unmanaged
            => Fault.Unless(rows.Count <= InternalMetalTypes.warp_most_rows, ImagingReason.Miscounted, (kind, rows.Count))
                .Map(_ => BoundRecord.Of(new Warp_rows { map = Of(kind), count = (uint)rows.Count }).Joined<T>([.. rows]));

        Fin<BoundRecord> Read(WarpMap.Pictured picture, warp_reading reading, Matrix4x4 gain, Option<Sampling> sampling = default, float carried = 0f)
            => BoundRecord.Of(bind => new Warp_picture {
                map = Of(warp_map_code.picture), reading = reading, plane = bind(picture.Plane), gain = gain, farthest = picture.Farthest.IfNone(Vector2.Zero),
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
                    Warp_mesh stated = new() { nodes = (Vector128<float>*)nodes, columns = (uint)mesh.Columns, rows = (uint)rows };
                    Vector2 farthest = NativeMethods.imaging_warp_mesh_plane(&stated, (Vector128<float>*)written);
                    return Picture.Table(plane, mesh.Columns).Map(WarpMap.Pictured (table) => new WarpMap.Places(table) { Farthest = InShortSides(farthest) });
                }
            });
        }

        Option<Vector2> InShortSides(Vector2 shares) => canvas.Map(size => shares * size.Point(Vector2.One) / size.ShortSide);
    }

    // --- [STROKES]

    private static Warp_stroke Stroke(LiquifyStroke stroke)
        => new() {
            center = stroke.Center, travel = stroke.Travel, radius = stroke.Radius, pressure = stroke.Pressure, turn = (float)stroke.Turn.Radians, falloff = stroke.Falloff,
            restored = stroke.Restored, frozen = stroke.Frozen, resting = stroke.Resting,
        };

    private static unsafe Warp_brushing Brushing(Seq<LiquifyStroke> strokes, PixelExtent canvas, PinnedMemory pins)
        => new() { work = new Warp_brushwork { width = (uint)canvas.Width, height = (uint)canvas.Height, count = (uint)strokes.Count }, strokes = pins.Of<Warp_stroke>(strokes.Map(Stroke).ToArray()) };

    private static unsafe Vector2 Farthest(Seq<LiquifyStroke> strokes, PixelExtent canvas) {
        using PinnedMemory pins = new();
        Warp_brushing stated = Brushing(strokes, canvas, pins);
        return NativeMethods.imaging_warp_strokes_farthest(&stated);
    }

    [Description("Strokes as a plane of moves. Over a whole picture a part of which is drawn it is as fine as the finest brush asks, and else as large as the picture")]
    internal static Fin<PlannedOperation> Brushed(ImageFilter.Brushwork brushwork, PixelExtent size) {
        PixelExtent canvas = brushwork.Canvas.IfNone(size);
        return brushwork.Canvas.Match(Some: whole => Fine(brushwork.Strokes, whole), None: () => size).Map(plane => PlannedOperation.Of(
            nameof(NativeMethods.imaging_warp_strokes_plan), pins => Brushing(brushwork.Strokes, canvas, pins), warp_strokes_role.offsets) with { Size = plane, Resizes = true });
    }

    private static unsafe Fin<PixelExtent> Fine(Seq<LiquifyStroke> strokes, PixelExtent canvas) {
        using PinnedMemory pins = new();
        Warp_brushing stated = Brushing(strokes, canvas, pins);
        float share = NativeMethods.imaging_warp_strokes_detail(&stated) / canvas.ShortSide;
        return PixelExtent.Validated((int)float.Ceiling(canvas.Width * share), (int)float.Ceiling(canvas.Height * share));
    }
}
