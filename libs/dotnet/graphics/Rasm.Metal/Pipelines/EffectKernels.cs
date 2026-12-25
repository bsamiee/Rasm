using System.Numerics;
using MathNet.Numerics;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Traversals;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectKernels {
    private static PixelPass Flat { get; } = PixelPass.Table([Vector4.One]).ThrowIfFail();

    // --- [DRAFTING]

    internal static Fin<Work> Encode(Drafting field)
        => field switch {
            Drafting.SurfaceMarks surface =>
                from style in Styles(surface.Print)
                let heading = (float)surface.Print.Angle.Radians
                from valid in Fault.Unless(surface.Spacing is >= 1f and <= float.MaxValue && float.IsFinite(heading)
                    && surface.Print is { ProjectionSharpness: >= 0f and < float.PositiveInfinity, ToneGamma: > 0f and < float.PositiveInfinity }
                    && float.IsFinite(1f / surface.Print.ToneGamma),
                    ImagingReason.Range, (surface.Spacing, surface.Print.Angle, surface.Print.ProjectionSharpness, surface.Print.ToneGamma))
                select (Work)Dispatch(new Surface_print {
                    style = new Vector4(surface.Spacing, heading, style.First, style.Second),
                    paper = surface.Working.Linear(surface.Print.Paper),
                    ink = surface.Working.Linear(surface.Print.Ink),
                    cross = style.Cross,
                    luminance = surface.Working.Luminance,
                    dots = style.Dots,
                    has_normals = surface.NormalMap.IsSome.Flag,
                    projection = new metal_print_projection {
                        sharpness = surface.Print.ProjectionSharpness,
                        gamma = surface.Print.ToneGamma,
                        minimum_aspect = surface.Print.MinimumProjectionAspect.Map(static aspect => (float)aspect).IfNone(style.MinimumAspect),
                    },
                }, [surface.Positions, surface.NormalMap.IfNone(surface.Positions), surface.Light], taps: 12L),
            Drafting.Bands bands =>
                from valid in Fault.Unless(bands.Contours is {
                    Interval: > 0f and < float.PositiveInfinity, IndexEvery: > 0, BandFill: >= 0f and <= 1f,
                } && bands.LineWidth is >= 0f and <= float.MaxValue && bands.IndexWidth is >= 0f and <= float.MaxValue
                    && bands.Channel.Key is >= 0 and <= 3 && float.IsFinite(bands.Contours.Origin)
                    && float.IsFinite(bands.Contours.Range.High - bands.Contours.Range.Low) && bands.Contours.Range is { Low: var low, High: var high } && low < high,
                    ImagingReason.Range, (bands.Contours, bands.Channel))
                from ramp in PixelTable.Row(bands.Ramp.Samples.AsSpan())
                select (Work)Dispatch(new Isoline_band {
                    style = new Vector4(bands.Contours.Interval, bands.Contours.IndexEvery, bands.LineWidth, bands.Contours.BandFill),
                    range = new Vector2(bands.Contours.Range.Low, bands.Contours.Range.High),
                    ink = bands.Ink,
                    origin = bands.Contours.Origin,
                    channel = (uint)bands.Channel.Key,
                    index_width = bands.IndexWidth,
                }, [bands.Scalar, bands.LabelMask.IfNone(Clear)], taps: 7L, tables: [ramp]),
        };

    private static Fin<(float First, float Second, Vector2 Cross, uint Dots, float MinimumAspect)> Styles(SurfacePrint style)
        => style switch {
            SurfacePrint.Hatch {
                Wobble: >= 0f and <= 0.45f, Width: >= 0f and <= 0.5f,
                CrossThreshold: >= 0f and <= 1f, CrossSoftness: >= 0f and <= 1f,
            } hatch =>
                (hatch.Wobble, hatch.CrossThreshold, new Vector2(hatch.Width, hatch.CrossSoftness), 0u, 0.25f),
            SurfacePrint.Dots { Contrast: >= 0f and <= float.MaxValue, Radius: >= 0f and <= 0.707107f } dots =>
                (dots.Contrast, dots.Radius, Vector2.Zero, 1u, 0.15f),
            SurfacePrint.Hatch or SurfacePrint.Dots => Fault.Of(ImagingReason.Range, style),
        };

    // --- [SHADING]

    internal static Fin<Work> Encode(Shading field, PixelExtent extent)
        => field switch {
            Shading.Occlusion occlusion => Occluded(occlusion, extent),
            Shading.Shadow shadow =>
                Dispatch(new Render_shadow {
                    camera = shadow.Camera.Parameters(),
                    sun = new Vector4(Vector3.Normalize(shadow.Sun), float.Cos((float)shadow.Settings.Radius.Radians)),
                    up = new Vector4(Vector3.Normalize(shadow.Settings.Up), 0f),
                    tracing = new Vector4((float)shadow.Settings.Reach.Meters, (float)shadow.Settings.Thickness.Meters,
                        (float)shadow.Settings.Bias.Meters, shadow.Settings.Strength),
                    steps = (uint)shadow.Settings.Steps,
                    samples = (uint)shadow.Settings.Samples,
                    seed = unchecked((uint)shadow.Settings.Seed),
                    frame = shadow.Period,
                    soft = new Vector2(shadow.Settings.Softness.Near, shadow.Settings.Softness.Far),
                    fade = shadow.Settings.Fade,
                    grazing = shadow.Settings.Grazing,
                    has_normals = shadow.NormalMap.IsSome.Flag,
                },
                [shadow.PositionMap, shadow.NormalMap.IfNone(shadow.PositionMap), shadow.Input], taps: (long)shadow.Settings.Steps * shadow.Settings.Samples),
        };

    private static Work.Kernel Occluded(Shading.Occlusion pass, PixelExtent extent) {
        AmbientOcclusion settings = pass.Settings;
        PixelPass normals = pass.NormalMap.IfNone(pass.PositionMap);
        PixelPass measured = new PixelPass.Kernel(new PixelKernel<Render_occlusion>(new Render_occlusion {
            camera = pass.Camera.Parameters(),
            style = new Vector4((float)settings.Radius.Meters, (float)settings.Thickness.Meters, settings.Strength, settings.Slices),
            steps = (uint)settings.Steps,
            seed = unchecked((uint)settings.Seed),
            frame = pass.Period,
            has_normals = pass.NormalMap.IsSome.Flag,
        }) { Taps = 2L * settings.Steps * settings.Slices }, [pass.PositionMap, normals], extent);

        return Dispatch(new Filter_occlusion {
            smoothing = (float)settings.Smoothing.Meters,
            normal_power = settings.NormalPower,
            stride = (uint)settings.FilterStride,
        }, [measured, pass.PositionMap, pass.Input], taps: 13L);
    }

    // --- [REPROJECTION]

    internal static Fin<Work> Encode(Reprojection field, PixelExtent extent) {
        return field switch {
            Reprojection.Relight light =>
                from layout in Fault.Unless(light.Lights.Width is 3, ImagingReason.Miscounted, light.Lights.Width)
                let count = light.Lights.Texels.Length / light.Lights.Width
                from bound in Fault.Unless(count <= (int)MetalTypes.relight_most_lights, ImagingReason.Miscounted, count)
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
                from valid in Fault.Unless(blur.Shutter.IsValid && blur.Taps is > 0 and <= (int)MetalTypes.metal_motion_most_taps
                    && blur.Tile is > 0 and <= (int)MetalTypes.metal_motion_most_tile && blur.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, blur)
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
                from valid in Fault.Unless(between.Moment is >= 0f and <= 1f && between.Tile is > 0 and <= (int)MetalTypes.metal_motion_most_tile, ImagingReason.Range, between)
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
            return new() { reach = float.Min((float)reach.Pixels(extent), side * (int)MetalTypes.metal_motion_most_neighbors), tile = (uint)side };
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
                static (held, _) => Reduced(held[^1].Picture, held[^1].Extent).Map(next => held.Add(next))).As();
        }

        PixelPass Descended(FlowSettings settings, Seq<((PixelPass Picture, PixelExtent Extent) First, (PixelPass Picture, PixelExtent Extent) Second)> pairs) {
            PixelKernel<Optical_flow> matched = new(new Optical_flow { contrast = settings.Contrast, outlier = settings.Outlier, steps = (uint)settings.Steps }) { Taps = 166L + 25L * settings.Steps };
            return pairs.Fold(Clear, (coarse, pair) => toSeq(Range(0, pair.First.Extent == extent ? 1 : 2)).Fold(coarse, (held, _) =>
                new PixelPass.Kernel(matched, [pair.First.Picture, pair.Second.Picture, held], pair.First.Extent)));
        }
    }

    // --- [FINISHING]

    internal static Work.Kernel Encode(Finishing field)
        => field switch {
            Finishing.Debanding deband => Dispatch(deband.Parameters(), [deband.Picture], taps: 5),
            Finishing.Antialiasing edges => Dispatch(edges.Parameters(edges.Encoded.Flag), [edges.Picture, edges.Protection.IfNone(Clear)], taps: 7L + 4L * edges.Search),
            Finishing.EncodeGain encode => Dispatch(Gains(encode.Map, encode.Gamut.Luminance), [encode.Standard, encode.Alternate], taps: 2),
            Finishing.DecodeGain decode => Dispatch(Gains(decode.Map).Parameters(decode.Weight, decode.Map.Channels.Map(rgb: 3u, luminance: 1u)), [decode.Standard, decode.Gain], taps: 2),
            Finishing.Leak leak => Dispatch(new Light_leak {
                color = leak.Color,
                light = leak.Settings.Parameters((float)double.Ieee754Remainder(leak.Settings.Angle.Radians, double.Tau), leak.Time, leak.Exposure),
            }, [], taps: leak.Settings.Lobes),
            Finishing.Engraving engraving => Dispatch(engraving.Parameters(engraving.Relief.Map(static map => map.Kind.Map(height: 1u, normal: 2u)).IfNone(0u)),
                [engraving.Picture, engraving.Palette, engraving.Relief.Map(static map => map.Picture).IfNone(Clear)]),
        };

    private static Gain_encode Gains(GainMap map, Vector3 luminance = default) {
        Vector3 Lanes(Vector3 values) => map.Channels.Map(rgb: values, luminance: new Vector3(values.X));
        return new Gain_encode {
            minimum = Lanes(map.MinimumLogGain), maximum = Lanes(map.MaximumLogGain), gamma = Lanes(map.Gamma),
            standard_offset = Lanes(map.StandardOffset), alternate_offset = Lanes(map.AlternateOffset),
            luminance = map.Channels.Map(rgb: Vector3.Zero, luminance: luminance),
        };
    }

    // --- [MATCHING]

    internal static Fin<Work> Encode(Matching field, PixelExtent extent)
        => field switch {
            Matching.Lattice lattice => Fault.Unless(
                    extent == Matching.Lattice.Extent && !lattice.References.IsEmpty && lattice.Rounds is >= 1 and <= 256 && lattice.Smoothing is >= 0 and <= 64
                        && lattice.Adaptation is >= 0f and <= 1f && lattice.Span > 0f, ImagingReason.Range, lattice)
                .Map(_ => Work.Draw(lattice, new TensorImage(extent), LocalContrast.Matched)),
            Matching.Apply apply =>
                (Fault.Unless(apply.Transfer.Field is Matching.Lattice, ImagingReason.Unsupported, apply.Transfer.Field),
                    Fault.Unless(
                        apply.Strength is >= 0f and <= 1f && apply.Tone is >= 0f and <= 1f && apply.Color is >= 0f and <= 1f && apply.Limit > 0f
                        && apply.NeutralProtection is >= 0f and <= 1f && apply.NeutralReach > 0f && apply.Protection is >= 0f and <= 1f && apply.ProtectedReach > 0f,
                        ImagingReason.Range, apply))
                .Apply(Work (_, _) => new Work.Kernel(Parameters.Of(new Color_match {
                    strength = apply.Strength, tone = apply.Tone, color = apply.Color, limit = apply.Limit, neutral_protection = apply.NeutralProtection,
                    neutral_reach = apply.NeutralReach, protected_color = apply.ProtectedColor, protected_reach = apply.ProtectedReach, protection = apply.Protection,
                }).Called("color_match_applied", 4L), [apply.Source, new PixelPass.Retained(apply.Transfer), apply.Kept.IfNone(Clear)])).As(),
        };

    // --- [ENHANCEMENT]

    internal static Fin<Work> Encode(Enhancement field, PixelExtent extent)
        => field switch {
            Enhancement.Guided guide => Fault.Unless(guide.Radius > 0 && guide.Downsample > 0 && guide.Epsilon is > 0f and < float.PositiveInfinity, ImagingReason.Range, guide)
                .Map(_ => Work.Draw((Guide: guide, Extent: extent), new TensorImage(extent),
                    static (scope, state, destination) => Guided(scope, state.Guide, state.Extent, destination))),
            Enhancement.Haze haze =>
                from valid in Fault.Unless(float.IsFinite(haze.Strength) && haze.MinimumTransmission is > 0f and <= 1f && haze.Density is >= 0f and < float.PositiveInfinity
                        && haze.Air.X is > 0f and < float.PositiveInfinity && haze.Air.Y is > 0f and < float.PositiveInfinity && haze.Air.Z is > 0f and < float.PositiveInfinity
                        && haze.AirTolerance is >= 0f and < float.PositiveInfinity && haze.RefinementRadius >= 0
                        && haze.RefinementRadius <= int.Max(extent.Width, extent.Height) && haze.Epsilon is > 0f and < float.PositiveInfinity,
                    ImagingReason.Range, haze)
                let estimate = new PixelPass.Kernel(new PixelKernel<Depth_haze>(new Depth_haze { air = haze.Air, density = haze.Density }), [haze.Distances, haze.Picture], extent)
                let refined = haze.RefinementRadius switch {
                    0 => (PixelPass)estimate,
                    var radius => new PixelPass.Filtered(estimate, new ImageFilter.Guided(haze.Picture.Straight, 2 * radius + 1, haze.Epsilon)),
                }
                select (Work)new Work.Kernel(Parameters.Of(new Haze {
                    air = haze.Air, strength = haze.Strength, minimum_transmission = haze.MinimumTransmission, air_tolerance = haze.AirTolerance,
                }).Called("remove_haze"), [haze.Picture, refined]),
        };

    private static IO<Unit> Guided(CommandScope scope, Enhancement.Guided filter, PixelExtent extent, MPSImage destination) {
        int rows = (extent.Height - 1) / filter.Downsample + 1;
        int width = (extent.Width - 1) / filter.Downsample + 1;
        const int Channels = 4;
        uint radius = (uint)((int.Min(filter.Radius, int.Max(extent.Width, extent.Height)) - 1) / filter.Downsample + 1);
        return (from fields in IO.lift(PixelExtent.Validated(width, checked(rows * Channels)))
                from picture in scope.Image(filter.Picture)
                from guide in scope.Image(filter.Guide)
                from source in IO.lift(picture.Dimensions)
                from guidance in IO.lift(guide.Dimensions)
                let external = !ReferenceEquals(picture, guide)
                let intervals = Intervals(width, source.Width, guidance.Width) * (long)Intervals(rows, source.Height, guidance.Height)
                from moments in scope.Scratch(fields)
                from prepared in scope.Dispatch(Kernel(new Guided_moments {
                    rows = (uint)rows, channels = Channels, luminance = filter.Luminance, external_guide = external.Flag,
                }, external ? 2L * intervals : intervals) with { Block = (1, Channels) }, moments, [picture, guide])
                from fitted in Seq((X: true, Epsilon: 0f), (X: false, filter.Epsilon), (X: true, Epsilon: 0f), (X: false, Epsilon: 0f))
                    .Filter(step => (step.X ? width : rows) > 1 || step.Epsilon > 0f)
                    .FoldM(moments, (prior, step) => scope.Chain(fields, prior, (input, output) => scope.Dispatch(new Guided_average {
                        radius = radius, rows = (uint)rows, column = (!step.X).Flag, tolerance = step.Epsilon,
                    }, output, [input], GatherReads(step.X ? width : rows, radius))))
                from restored in scope.Dispatch(new Guided_reconstruction { rows = (uint)rows, channels = Channels, luminance = filter.Luminance },
                    destination, [guide, fitted], Channels + (extent == guidance ? 1L : 4L))
                select restored).Bracket();

        static int Intervals(int length, int picture, int guide)
            => Segments(picture, length) + (picture == guide ? 0 : Segments(guide, length) - 1);

        static long GatherReads(int length, uint radius) {
            long span = long.Min(length, 2L * radius + 1L);
            return span is 1L ? 1L : span / 2L + 2L;
        }
    }

    internal static Fin<PixelPass> AreaMean(PixelPass input, PixelExtent extent)
        => toSeq(Range(0, BitOperations.Log2((uint)int.Max(extent.Width, extent.Height))))
            .FoldM((Picture: input, Extent: extent), static (held, _) => Reduced(held.Picture, held.Extent)).As().Map(static held => held.Picture);

    private static Fin<(PixelPass Picture, PixelExtent Extent)> Reduced(PixelPass picture, PixelExtent extent)
        => PixelExtent.Validated(int.Max(1, extent.Width / 2), int.Max(1, extent.Height / 2)).Map(size => (
            (PixelPass)new PixelPass.Kernel(Unary("image_pyramid", FootprintReads(extent, size)), [picture], size), size));

    internal static long FootprintReads(PixelExtent source, PixelExtent target)
        => (long)Segments(source.Width, target.Width) * Segments(source.Height, target.Height);

    private static int Segments(int source, int target)
        => 1 + (target + source - (int)Euclid.GreatestCommonDivisor(source, target) - 1) / target;
}
