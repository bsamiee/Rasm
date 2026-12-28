using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reprojections {
    private static Picture Flat { get; } = Picture.Table([Vector4.One]).ThrowIfFail();

    private static Seq<(int Index, uint Value)> DepthPicture { get; } = [((int)InternalMetalTypes.reprojection_constant_depth_picture, 1u)];

    internal static Fin<Work> Encode(Reprojection field, PixelExtent extent) {
        return field switch {
            Reprojection.Relight light =>
                from bound in Fault.Unless(light.Lamps.Count <= (int)InternalMetalTypes.relight_most_lights, ImagingReason.Miscounted, light.Lamps.Count)
                select (Work)new Work.Kernel(Kernel(new Depth_relight {
                    view = light.Camera.Metric(),
                    discontinuity = light.Discontinuity,
                    shadow_bias = light.ShadowBias,
                    roughness = light.Roughness,
                    prior_illumination = light.PriorIllumination,
                    lights = (uint)light.Lamps.Count,
                    has_normals = light.Normal.IsSome.Flag,
                    has_albedo = light.Albedo.IsSome.Flag,
                }, taps: 4L + 8L * light.Lamps.Count) with {
                    Constants = DepthPicture,
                    Companion = MemoryMarshal.AsBytes(new ReadOnlySpan<Relight_lamp>([.. light.Lamps.Map(static lamp => new Relight_lamp {
                        place = lamp.Place, range = lamp.Range, radiance = lamp.Radiance, angular_radius = lamp.AngularRadius, shadow_distance = lamp.ShadowDistance, rim = lamp.Rim,
                    })])).ToArray(),
                }, [light.Picture, light.Depth, light.Normal.IfNone(light.Depth), light.Albedo.IfNone(light.Depth)]),
            Reprojection.Blur blur =>
                from valid in Fault.Unless(blur.Shutter.IsValid && blur.Interval > NodaTime.Duration.Zero && Vector2.AllWhereAllBitsSet(Vector2.IsFinite(blur.Readout)) && blur.Taps is > 0 and <= (int)CameraTypes.metal_motion_most_taps
                    && blur.Tile is > 0 and <= (int)CameraTypes.metal_motion_most_tile && blur.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, blur)
                let depth = blur.Depth.IfNone(Flat)
                let record = new Camera_blur {
                    depth = ShaderTypes.Metered,
                    discontinuity = blur.Discontinuity,
                    motion = Tiled(blur.Radius, blur.Tile) with {
                        shutter = new metal_shutter {
                            exposure = (float)blur.Shutter.Exposure.TotalSeconds, interval = (float)blur.Interval.TotalSeconds,
                            opening = blur.Shutter.Opening, closing = blur.Shutter.Closing, phase = blur.Shutter.Phase, readout = blur.Readout,
                        },
                        taps = (uint)blur.Taps,
                    },
                }
                from maxima in Fastest(record, blur.Motion, depth)
                select (Work)(record.motion.reach is 0f || blur.Taps is 1
                    ? Kernel(Unary("present_copy"), [blur.Picture])
                    : Kernel(new PixelKernel<Camera_blur>(record) with {
                        Entry = "camera_motion_blur",
                        Constants = DepthPicture,
                        Taps = TileReads(record.motion) + 8L * long.Min(blur.Taps, 2L * (long)float.Ceiling(record.motion.reach) + 1L),
                    }, [blur.Picture, blur.Motion, maxima, depth])),
            Reprojection.Velocity moved =>
                new Work.Kernel(Kernel(new Frame_motion { current = moved.Current.Metric(), previous = moved.Previous.Parameters() }), [moved.Depth]),
            Reprojection.Flow { Settings: var settings } flow =>
                from valid in Fault.Unless(settings is {
                    Contrast: > 0f and <= 1f, Outlier: > 0f and <= 1f, Steps: > 0 and <= (int)InternalMetalTypes.imaging_flow_most_steps,
                    Tolerance: > 0f and < float.PositiveInfinity, Relative: >= 0f and <= 1f, Cut: >= 0f and <= 1f,
                }, ImagingReason.Range, settings)
                from pictures in Levels(flow.Picture, settings)
                from targets in Levels(flow.Target, settings)
                let pairs = pictures.Zip(targets).Rev().Strict()
                let forward = Descended(settings, pairs)
                let backward = Descended(settings, pairs.Map(static pair => (First: pair.Second, Second: pair.First)))
                from shot in PixelExtent.Validated(1, 1)
                from lanes in PixelExtent.Validated((int)InternalMetalTypes.reprojection_tile_lanes, 1)
                let record = Matching(settings)
                let cut = new Picture.Kernel(new PixelKernel<Imaging_flow>(record) with { Entry = "imaging_flow_cut", Taps = 1L << 15, Group = lanes }, [forward, backward, flow.Picture], shot)
                select (Work)Kernel(new PixelKernel<Imaging_flow>(record) with { Entry = "imaging_flow_agreement", Taps = 2L }, [forward, backward, cut]),
            Reprojection.Between between =>
                from valid in Fault.Unless(between.Moment is >= 0f and <= 1f && between.Interval is > 0f and < float.PositiveInfinity, ImagingReason.Range, between)
                let first = between.Forward.IfNone(() => between.Backward.Map(held => ReadAfter(held, -between.Interval))
                    .IfNone(() => Found(between.Picture, between.Next, between.Settings, between.Interval)))
                let second = between.Backward.IfNone(() => between.Forward.Map(held => ReadAfter(held, between.Interval))
                    .IfNone(() => Found(between.Next, between.Picture, between.Settings, -between.Interval)))
                let since = Followed(between.Settings.Reach, between.Moment * between.Interval)
                let until = Followed(between.Settings.Reach, (between.Moment - 1f) * between.Interval)
                from crossing in Choices(first, since)
                from returning in Choices(second, until)
                select (Work)new Work.Kernel(
                    Kernel(new Imaging_frame_between {
                        flow = Matching(between.Settings), forward = first.Field, backward = second.Field, interval = between.Interval, moment = between.Moment,
                    }, 96L) with { Companion = MemoryMarshal.AsBytes(new ReadOnlySpan<imaging_motion_tiles>([since, until])).ToArray() },
                    [between.Picture, between.Next, first.Vectors, second.Vectors, crossing, returning]),
        };

        Imaging_flow Matching(FlowSettings settings)
            => new() {
                contrast = settings.Contrast, outlier = settings.Outlier, reach = (float)settings.Reach, tolerance = settings.Tolerance, relative = settings.Relative, cut = settings.Cut,
                steps = (uint)settings.Steps,
            };

        (Picture Vectors, motion_field Field) Found(Picture picture, Picture target, FlowSettings settings, float seconds)
            => (new Picture.Generated(extent, new Reprojection.Flow(picture, target, settings)), ShadingTypes.motion_field_displacement(seconds));

        static (Picture Vectors, motion_field Field) ReadAfter((Picture Vectors, motion_field Field) held, float seconds)
            => held with { Field = held.Field with { moment = held.Field.moment - seconds } };

        imaging_motion_tiles Followed(ShortSideLength reach, float seconds)
            => CameraTypes.imaging_motion_tiled(new Vector2(float.Min(seconds, 0f), float.Max(seconds, 0f)), (float)reach.Pixels(extent), (uint)extent.Width, (uint)extent.Height);

        Fin<Picture> Choices((Picture Vectors, motion_field Field) motion, imaging_motion_tiles followed)
            => from tiles in Tiles((int)followed.tile)
               from pairs in PixelExtent.Validated(tiles.Width, tiles.Height * (int)CameraTypes.imaging_motion_choice_limit / 2)
               from lanes in PixelExtent.Validated((int)InternalMetalTypes.reprojection_tile_lanes, 1)
               let record = Parameters.Of(followed).Bytes
               let extremes = new PixelKernel(typeof(KernelPrograms).Assembly, "imaging_motion_extremes", 2L * followed.tile * followed.tile, Parameters.Of(motion.Field).Bytes) {
                   Group = lanes, Companion = record,
               }
               let choices = new PixelKernel(typeof(KernelPrograms).Assembly, "imaging_motion_choices", 256L, record)
               select (Picture)new Picture.Kernel(choices, [new Picture.Kernel(extremes, [motion.Vectors], tiles)], pairs);

        metal_motion_blur Tiled(ShortSideLength reach, int tile) {
            int side = int.Min(tile, int.Max(extent.Width, extent.Height));
            return new() { reach = float.Min((float)reach.Pixels(extent), side * (int)CameraTypes.metal_motion_most_neighbors), tile = (uint)side };
        }

        long TileReads(metal_motion_blur motion) {
            return Span(extent.Width) * Span(extent.Height);

            long Span(int length) => long.Min((length - 1) / motion.tile + 1L, 2L + (long)float.Ceiling(2f * (motion.reach + 1f) / motion.tile));
        }

        Fin<PixelExtent> Tiles(int side) => PixelExtent.Validated((extent.Width - 1) / side + 1, (extent.Height - 1) / side + 1);

        Fin<Picture> Fastest(Camera_blur blur, Picture velocity, Picture depth) {
            int tile = (int)blur.motion.tile;
            return from tiles in Tiles(tile)
                   from lanes in PixelExtent.Validated((int)InternalMetalTypes.reprojection_tile_lanes, 1)
                   select (Picture)new Picture.Kernel(
                       new PixelKernel<Camera_blur>(blur) with { Entry = "camera_motion_maximum", Constants = DepthPicture, Taps = 4L + (long)tile * tile, Group = lanes }, [velocity, depth], tiles);
        }

        Fin<Seq<(Picture Picture, PixelExtent Extent)>> Levels(Picture source, FlowSettings settings) {
            int reductions = int.Clamp((int)double.Ceiling(double.Log2(double.Max(settings.Reach.Pixels(extent), 1d))), 1, int.Max(1, BitOperations.Log2((uint)extent.ShortSide) - 2));
            return toSeq(Range(0, reductions)).FoldM(Seq((Picture: source, Extent: extent)),
                static (held, _) => Resampling.Halved(held[^1].Picture, held[^1].Extent).Map(next => held.Add(next))).As();
        }

        Picture Descended(FlowSettings settings, Seq<((Picture Picture, PixelExtent Extent) First, (Picture Picture, PixelExtent Extent) Second)> pairs) {
            PixelKernel<Imaging_flow> matched = new PixelKernel<Imaging_flow>(Matching(settings)) with { Entry = "imaging_flow_match", Taps = 166L + 25L * settings.Steps };
            return pairs.Fold(Clear, (coarse, pair) => toSeq(Range(0, pair.First.Extent == extent ? 1 : 2)).Fold(coarse, (held, _) =>
                new Picture.Kernel(matched, [pair.First.Picture, pair.Second.Picture, held], pair.First.Extent)));
        }
    }
}
