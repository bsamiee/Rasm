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
            Reprojection.Blur motion => Fault.Unless(motion.Tile is > 0 and <= 4096 && motion.Taps > 0
                    && motion.Shutter is >= 0f and <= 1f && motion.Radius is >= 0f and < float.PositiveInfinity
                    && motion.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, motion)
                .Bind<Work>(_ => motion is { Shutter: 0f } or { Radius: 0f } or { Taps: 1 }
                    ? Kernel(Unary("present_copy"), [motion.Picture])
                    : Moving(motion)),
        };

        Fin<Work> Moving(Reprojection.Blur motion)
            => from tiles in PixelExtent.Validated((extent.Width - 1) / motion.Tile + 1, (extent.Height - 1) / motion.Tile + 1)
               let longest = int.Max(extent.Width, extent.Height)
               let tile = int.Min(motion.Tile, longest)
               let blur = new Camera_blur {
                   discontinuity = motion.Discontinuity, shutter = motion.Shutter,
                   reach = 2f * float.Min(motion.Radius, longest), taps = (uint)motion.Taps, tile = (uint)tile,
               }
               let rounded = blur.reach * (1f + 0.5f * ((float)Half.BitIncrement((Half)1f) - 1f))
               let window = 1L + (long)float.Ceiling((rounded + 3f) / blur.tile)
               let tileReads = long.Min(tiles.Width, window) * long.Min(tiles.Height, window)
               let taps = long.Min(motion.Taps, long.Max(8L, 2L * (long)float.Ceiling(rounded)))
               let velocity = new PixelPass.Kernel(new PixelKernel<Camera_velocity>(new Camera_velocity {
                   current = motion.Current.Parameters(), previous = motion.Previous.Parameters(), blur = blur,
               }) { Taps = 4L }, [motion.Depth], extent)
               let peaks = 4L + (long)tile * tile
               let maxima = new PixelPass.Kernel(new PixelKernel<Camera_blur>(blur) with { Entry = "camera_motion_maximum", Taps = peaks }, [velocity, motion.Depth], tiles)
               select (Work)Kernel(new PixelKernel<Camera_blur>(blur) with { Entry = "camera_motion_blur", Taps = 6L + tileReads + 6L * taps },
                   [motion.Picture, velocity, maxima, motion.Depth]);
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
            Matching.Statistics statistics => Fault.Unless(extent == Matching.Statistics.Extent, MetalReason.Mismatch, (extent, Matching.Statistics.Extent))
                .Map<Work>(_ => WholeSurface(Parameters.NoArguments, "match_statistics", extent, [statistics.Source, statistics.Reference], 32768L)),
            Matching.Model model => Fault.Unless(extent == Matching.Model.Extent, MetalReason.Mismatch, (extent, Matching.Model.Extent))
                .Map<Work>(_ => WholeSurface(Parameters.NoArguments, "match_solve", extent, [model.Observations], (long)extent.Width * extent.Width)),
            Matching.Apply apply =>
                (Fault.Unless(apply.Transfer.Field is Matching.Model, ImagingReason.Unsupported, apply.Transfer.Field),
                    Fault.Unless(
                        apply.Strength is >= 0f and <= 1f && apply.Tone is >= 0f and <= 1f && apply.Color is >= 0f and <= 1f
                        && apply.NeutralProtection is >= 0f and <= 1f && apply.SkinProtection is >= 0f and <= 1f,
                        ImagingReason.Range, apply))
                .Apply(Work (_, _) => Dispatch(apply.Parameters(), [apply.Source, new PixelPass.Retained(apply.Transfer)], taps: 4L)).As(),
        };

    // --- [ENHANCEMENT]

    internal static Fin<Work> Encode(Enhancement field, PixelExtent extent)
        => field switch {
            Enhancement.Guided guide => Fault.Unless(guide.Radius > 0 && guide.Downsample > 0 && guide.Epsilon is > 0f and < float.PositiveInfinity, ImagingReason.Range, guide)
                .Map(_ => Work.Draw((Guide: guide, Extent: extent), new TensorImage(extent),
                    static (scope, state, destination) => Guided(scope, state.Guide, state.Extent, destination))),
            Enhancement.Pyramid pyramid => Pyramid(pyramid.Picture, pyramid.Gains,
                pyramid.EdgeThreshold, pyramid.Shadows, pyramid.Highlights, pyramid.Luminance, extent),
            Enhancement.Haze haze =>
                from valid in Fault.Unless(haze.Strength is >= 0f and <= 1f && haze.MinimumTransmission is > 0f and <= 1f
                        && haze.Air.X is > 0f and < float.PositiveInfinity && haze.Air.Y is > 0f and < float.PositiveInfinity && haze.Air.Z is > 0f and < float.PositiveInfinity
                        && haze.RefinementRadius >= 0 && haze.RefinementRadius <= int.Max(extent.Width, extent.Height) && haze.Epsilon is > 0f and < float.PositiveInfinity,
                    ImagingReason.Range, haze)
                from estimate in haze.Estimate.Match(
                    Left: radius => Fault.Unless(radius >= 0 && radius <= int.Max(extent.Width, extent.Height), ImagingReason.Range, radius)
                        .Map(_ => Dark(haze.Picture, haze.Air, radius, extent)),
                    Right: depth => Fault.Unless(depth.Density is >= 0f and < float.PositiveInfinity, ImagingReason.Range, depth.Density)
                        .Map(_ => (PixelPass)new PixelPass.Kernel(
                            new PixelKernel<Depth_haze>(new Depth_haze { air = haze.Air, density = depth.Density }), [depth.Distances, haze.Picture], extent)))
                let refined = haze.RefinementRadius switch {
                    0 => estimate,
                    var radius => new PixelPass.Filtered(estimate, new ImageFilter.Guided(haze.Picture.Straight, 2 * radius + 1, haze.Epsilon)),
                }
                select (Work)Dispatch(new Remove_haze {
                    air = haze.Air, strength = haze.Strength, minimum_transmission = haze.MinimumTransmission,
                }, [haze.Picture, refined]),
        };

    // --- [GUIDED_FILTER]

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
                    rows = (uint)rows, luminance = filter.Luminance, external_guide = external.Flag,
                }, external ? 2L * intervals : intervals) with { Block = (1, Channels) }, moments, [picture, guide])
                from fitted in Seq((X: true, Epsilon: 0f), (X: false, filter.Epsilon), (X: true, Epsilon: 0f), (X: false, Epsilon: 0f))
                    .Filter(step => (step.X ? width : rows) > 1 || step.Epsilon > 0f)
                    .FoldM(moments, (prior, step) => scope.Chain(fields, prior, (input, output) => scope.Dispatch(new Guided_average {
                        radius = radius, rows = (uint)rows, column = (!step.X).Flag, tolerance = step.Epsilon,
                    }, output, [input], GatherReads(step.X ? width : rows, radius))))
                from restored in scope.Dispatch(new Guided_reconstruction { rows = (uint)rows, luminance = filter.Luminance },
                    destination, [guide, fitted], Channels + (extent == guidance ? 1L : 4L))
                select restored).Bracket();

        static int Intervals(int length, int picture, int guide)
            => Segments(picture, length) + (picture == guide ? 0 : Segments(guide, length) - 1);

        static long GatherReads(int length, uint radius) {
            long span = long.Min(length, 2L * radius + 1L);
            return span is 1L ? 1L : span / 2L + 2L;
        }
    }

    // --- [DEHAZE]

    private static PixelPass Dark(PixelPass picture, Vector3 air, int radius, PixelExtent extent) {
        int first = int.Min(radius, 1);
        PixelPass channel = new PixelPass.Kernel(new PixelKernel<Dark_channel>(new Dark_channel { air = air, stride = first }) { Taps = first is 0 ? 1 : 9 }, [picture], extent);
        return Window(first).Fold(channel, (prior, stride) =>
            new PixelPass.Kernel(new PixelKernel(typeof(KernelPrograms).Assembly, "dark_minimum", BitConverter.GetBytes(stride)) { Taps = 9 }, [prior], extent));

        Seq<int> Window(int covered) {
            int stride = int.Min(2 * covered + 1, radius - covered);
            return stride > 0 ? stride.Cons(Window(covered + stride)) : [];
        }
    }

    // --- [DETAIL_PYRAMID]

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

    private static Fin<Work> Pyramid(PixelPass picture, Seq<float> gains, float edge, float shadows, float highlights, Vector3 luminance, PixelExtent extent)
        => from valid in Fault.Unless(gains.ForAll(static gain => gain is >= 0f and < float.PositiveInfinity) && edge is > 0f and < float.PositiveInfinity
                && shadows is >= 0f and <= 1f && highlights is >= 0f and <= 1f
                && gains.Count <= BitOperations.Log2((uint)int.Max(extent.Width, extent.Height)), ImagingReason.Range, (gains, edge, shadows, highlights))
           from pyramid in gains.FoldM((Picture: picture, Extent: extent, Levels: Seq<Parameters>()), static (held, gain) =>
               Reduced(held.Picture, held.Extent).Map(reduced => (reduced.Picture, reduced.Extent,
                   held.Levels.Add(Parameters.Of(bind => new Detail_level { picture = bind(reduced.Picture), gain = gain }))))).As()
           let parameters = Parameters.Of(new Detail_pyramid {
               edge = edge, shadows = shadows, highlights = highlights, levels = (uint)gains.Count, luminance = luminance,
           }).Record(pyramid.Levels)
           select (Work)Dispatch<Detail_pyramid>(parameters, [picture], 1L + 4L * gains.Count);
}
