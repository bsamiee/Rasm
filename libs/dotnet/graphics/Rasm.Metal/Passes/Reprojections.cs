using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reprojections {
    private static PixelPass Flat { get; } = PixelPass.Table([Vector4.One]).ThrowIfFail();

    internal static Fin<Work> Encode(Reprojection field, PixelExtent extent) {
        return field switch {
            Reprojection.Relight light =>
                from layout in Fault.Unless(light.Lights.Width is 3, ImagingReason.Miscounted, light.Lights.Width)
                let count = light.Lights.Texels.Length / light.Lights.Width
                from bound in Fault.Unless(count <= (int)InternalMetalTypes.relight_most_lights, ImagingReason.Miscounted, count)
                select (Work)Dispatch(new Depth_relight {
                    camera = light.Camera.Parameters(),
                    discontinuity = light.Discontinuity,
                    shadow_bias = light.ShadowBias,
                    roughness = light.Roughness,
                    prior_illumination = light.PriorIllumination,
                    lights = (uint)count,
                    has_normals = light.Normal.IsSome.Flag,
                    has_albedo = light.Albedo.IsSome.Flag,
                }, [light.Picture, light.Depth, light.Normal.IfNone(light.Depth), light.Albedo.IfNone(light.Depth)], taps: 4L + 8L * count, tables: [light.Lights]),
            Reprojection.Blur blur =>
                from valid in Fault.Unless(blur.Shutter.IsValid && blur.Taps is > 0 and <= (int)ShadingTypes.metal_motion_most_taps
                    && blur.Tile is > 0 and <= (int)ShadingTypes.metal_motion_most_tile && blur.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, blur)
                let depth = blur.Depth.IfNone(Flat)
                let record = new Camera_blur {
                    discontinuity = blur.Discontinuity,
                    motion = Tiled(blur.Radius, blur.Tile) with {
                        shutter = new metal_shutter {
                            exposure = (float)blur.Shutter.Exposure.TotalSeconds, interval = (float)blur.Shutter.Interval.TotalSeconds,
                            opening = blur.Shutter.Opening, closing = blur.Shutter.Closing, phase = blur.Shutter.Phase, readout = blur.Shutter.Readout,
                        },
                        taps = (uint)blur.Taps,
                    },
                }
                from maxima in Fastest(record, blur.Motion, depth)
                select (Work)(record.motion.reach is 0f || blur.Taps is 1
                    ? Kernel(Unary("present_copy"), [blur.Picture])
                    : Kernel(new PixelKernel<Camera_blur>(record) with {
                        Entry = "camera_motion_blur", Taps = TileReads(record.motion) + 6L * long.Min(blur.Taps, 2L * (long)float.Ceiling(record.motion.reach) + 1L),
                    }, [blur.Picture, blur.Motion, maxima, depth])),
            Reprojection.Velocity moved =>
                Dispatch(new Camera_velocity { current = moved.Current.Parameters(), previous = moved.Previous.Parameters() }, [moved.Depth], taps: 4L),
            Reprojection.Flow { Settings: var settings } flow =>
                from valid in Fault.Unless(settings is {
                    Contrast: > 0f and <= 1f, Outlier: > 0f and <= 1f, Steps: > 0 and <= (int)InternalMetalTypes.optical_flow_most_steps,
                    Tolerance: > 0f and < float.PositiveInfinity, Relative: >= 0f and <= 1f,
                }, ImagingReason.Range, settings)
                from pictures in Levels(flow.Picture, settings)
                from targets in Levels(flow.Target, settings)
                let pairs = pictures.Zip(targets).Rev().Strict()
                let forward = Descended(settings, pairs)
                let backward = Descended(settings, pairs.Map(static pair => (First: pair.Second, Second: pair.First)))
                select (Work)Dispatch(new Flow_agreement { tolerance = settings.Tolerance, relative = settings.Relative }, [forward, backward], taps: 2L),
            Reprojection.Between between =>
                from valid in Fault.Unless(between.Moment is >= 0f and <= 1f && between.Tile is > 0 and <= (int)ShadingTypes.metal_motion_most_tile, ImagingReason.Range, between)
                let forward = (PixelPass)new PixelPass.Generated(extent, new Reprojection.Flow(between.Picture, between.Next, between.Settings))
                let backward = (PixelPass)new PixelPass.Generated(extent, new Reprojection.Flow(between.Next, between.Picture, between.Settings))
                let record = new Camera_blur { discontinuity = 1f, motion = Tiled(between.Settings.Reach, between.Tile) }
                from first in Fastest(record, forward, Flat)
                from second in Fastest(record, backward, Flat)
                select (Work)Dispatch(new Interpolated_frame { moment = between.Moment, reach = record.motion.reach, tile = record.motion.tile },
                    [between.Picture, between.Next, forward, backward, first, second], taps: 2L * (TileReads(record.motion) + 6L)),
        };

        metal_motion_blur Tiled(ShortSideLength reach, int tile) {
            int side = int.Min(tile, int.Max(extent.Width, extent.Height));
            return new() { reach = float.Min((float)reach.Pixels(extent), side * (int)ShadingTypes.metal_motion_most_neighbors), tile = (uint)side };
        }

        long TileReads(metal_motion_blur motion) {
            return Span(extent.Width) * Span(extent.Height);

            long Span(int length) => long.Min((length - 1) / motion.tile + 1L, 2L + (long)float.Ceiling(2f * (motion.reach + 1f) / motion.tile));
        }

        Fin<PixelPass> Fastest(Camera_blur blur, PixelPass velocity, PixelPass depth) {
            int tile = (int)blur.motion.tile;
            return PixelExtent.Validated((extent.Width - 1) / tile + 1, (extent.Height - 1) / tile + 1).Map(tiles => (PixelPass)new PixelPass.Kernel(
                new PixelKernel<Camera_blur>(blur) with { Entry = "camera_motion_maximum", Taps = 4L + (long)tile * tile }, [velocity, depth], tiles));
        }

        Fin<Seq<(PixelPass Picture, PixelExtent Extent)>> Levels(PixelPass source, FlowSettings settings) {
            int reductions = int.Clamp((int)double.Ceiling(double.Log2(double.Max(settings.Reach.Pixels(extent), 1d))), 1, int.Max(1, BitOperations.Log2((uint)extent.ShortSide) - 2));
            return toSeq(Range(0, reductions)).FoldM(Seq((Picture: source, Extent: extent)),
                static (held, _) => Resampling.Halved(held[^1].Picture, held[^1].Extent).Map(next => held.Add(next))).As();
        }

        PixelPass Descended(FlowSettings settings, Seq<((PixelPass Picture, PixelExtent Extent) First, (PixelPass Picture, PixelExtent Extent) Second)> pairs) {
            PixelKernel<Optical_flow> matched = new(new Optical_flow { contrast = settings.Contrast, outlier = settings.Outlier, steps = (uint)settings.Steps }) { Taps = 166L + 25L * settings.Steps };
            return pairs.Fold(Clear, (coarse, pair) => toSeq(Range(0, pair.First.Extent == extent ? 1 : 2)).Fold(coarse, (held, _) =>
                new PixelPass.Kernel(matched, [pair.First.Picture, pair.Second.Picture, held], pair.First.Extent)));
        }
    }
}
