using System.Numerics;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class ShaderCalls {
    private static readonly PixelPass s_clear = PixelPass.Table([Vector4.Zero]).ThrowIfFail();
    private static readonly PixelKernel s_octave = new(typeof(ShaderCalls).Assembly, "image_pyramid") { Taps = 9 };

    // --- [DRAFTING]

    private static Fin<Work> Encode(Drafting field)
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
                }, [bands.Scalar, bands.LabelMask.IfNone(s_clear)], taps: 7L, tables: [ramp]),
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

    private static Fin<Work> Encode(Shading field, PixelExtent extent)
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

    private static Fin<Work> Encode(Reprojection field, PixelExtent extent)
        => field switch {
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
            Reprojection.Blur motion =>
                from valid in Fault.Unless(motion.Tile is > 0 and <= 4096 && motion.Taps > 0
                    && motion.Shutter is >= 0f and <= 1f && motion.Radius is >= 0f and < float.PositiveInfinity
                    && motion.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, motion)
                from tiles in PixelExtent.Validated((extent.Width - 1) / motion.Tile + 1, (extent.Height - 1) / motion.Tile + 1)
                let blur = new Camera_blur {
                    discontinuity = motion.Discontinuity,
                    shutter = motion.Shutter,
                    reach = 2f * float.Min(motion.Radius, int.Max(extent.Width, extent.Height)),
                    taps = (uint)motion.Taps,
                    tile = (uint)motion.Tile,
                }
                let velocity = new PixelPass.Kernel(
                    new PixelKernel<Camera_velocity>(new Camera_velocity {
                        current = motion.Current.Parameters(),
                        previous = motion.Previous.Parameters(),
                        blur = blur,
                    }),
                    [motion.Depth], extent)
                let maxima = new PixelPass.Kernel(
                    new PixelKernel<Camera_blur>(blur) with { Entry = "camera_motion_maximum", Taps = (long)motion.Tile * motion.Tile },
                    [velocity, motion.Depth], tiles)
                select (Work)Kernel(
                    new PixelKernel<Camera_blur>(blur) with { Entry = "camera_motion_blur", Taps = 9L + 3L * motion.Taps },
                    [motion.Picture, velocity, maxima, motion.Depth]),
        };

    // --- [FINISHING]

    private static Work.Kernel EncodeGain(Finishing.EncodeGain encode) {
        GainMap map = encode.Map;
        return Dispatch(new Gain_encode {
            minimum = Lanes(map.Channels, map.MinimumLogGain),
            maximum = Lanes(map.Channels, map.MaximumLogGain),
            gamma = Lanes(map.Channels, map.Gamma),
            standard_offset = Lanes(map.Channels, map.StandardOffset),
            alternate_offset = Lanes(map.Channels, map.AlternateOffset),
            luminance = map.Channels.Map(rgb: Vector3.Zero, luminance: encode.Gamut.Luminance),
        }, [encode.Standard, encode.Alternate], taps: 2);
    }

    private static Work.Kernel DecodeGain(Finishing.DecodeGain decode) {
        GainMap map = decode.Map;
        return Dispatch(new Gain_decode {
            minimum = Lanes(map.Channels, map.MinimumLogGain),
            maximum = Lanes(map.Channels, map.MaximumLogGain),
            gamma = Lanes(map.Channels, map.Gamma),
            standard_offset = Lanes(map.Channels, map.StandardOffset),
            alternate_offset = Lanes(map.Channels, map.AlternateOffset),
            weight = decode.Weight,
            channels = map.Channels.Map(rgb: 3u, luminance: 1u),
        }, [decode.Standard, decode.Gain], taps: 2);
    }

    private static Vector3 Lanes(GainChannels channels, Vector3 values) => channels.Map(rgb: values, luminance: new Vector3(values.X));

    // --- [SKY]

    private static Fin<Work> SkyMatte(ProceduralField.SkyKey sky, PixelExtent frame)
        => from retention in Fault.Unless(sky.ReachRetention is >= 0f and <= 1f, ImagingReason.Range, sky.ReachRetention)
           let step = 1 + frame.ShortSide / PixelExtent.Reference.ShortSide
           from extent in PixelExtent.Validated(frame.Width / step, frame.Height / step)
           from coarseExtent in PixelExtent.Validated((extent.Width - 1) / 4 + 1, (extent.Height - 1) / 4 + 1)
           let source = extent == frame ? sky.Input : new PixelPass.Filtered(sky.Input, new ImageFilter.Scale(extent, Sampling.Linear))
           let key = new PixelPass.Kernel(Unary("sky_key", 5L), [source, sky.Profile], extent)
           let coarse = new PixelPass.Kernel(Unary("sky_coarse", 36L), [key], coarseExtent)
           from row in PixelExtent.Validated(coarseExtent.Width, 1)
           from column in PixelExtent.Validated(1, coarseExtent.Height)
           let scans = Seq((Axis: 2u, Line: column), (Axis: 0u, Line: row), (Axis: 1u, Line: row), (Axis: 3u, Line: column)).Map(scan =>
               new PixelKernel<Sky_sweep>(new Sky_sweep { axis = scan.Axis, retention = sky.ReachRetention }) {
                   Block = Some(scan.Line), Taps = 3L * scan.Line.Width * scan.Line.Height,
               }).Strict()
           let empty = new PixelPass.Point(coarse, new ColorTransform.Affine(Matrix4x4.CreateScale(0f)))
           let reached = (scans + scans).Fold(empty, (PixelPass prior, PixelKernel<Sky_sweep> scan) => new PixelPass.Kernel(scan, [coarse, prior], coarseExtent))
           let matte = new PixelPass.Kernel(Unary("sky_matte", 56L), [source, key, reached], extent)
           select (Work)Kernel(Unary("sky_refine", 9L), [sky.Input, matte]);

    // --- [MATCHING]

    private static readonly PixelExtent s_matchStatistics = PixelExtent.Validated(64, 4).ThrowIfFail();
    private static readonly PixelExtent s_matchModel = PixelExtent.Validated(64, 3).ThrowIfFail();

    private static Fin<Work> Encode(Matching field, PixelExtent extent)
        => field switch {
            Matching.Statistics statistics => Fault.Unless(extent == s_matchStatistics, MetalReason.Mismatch, (extent, s_matchStatistics))
                .Map<Work>(_ => WholeSurface(Parameters.NoArguments, "match_statistics", extent, [statistics.Source, statistics.Reference], 32768L)),
            Matching.Model model => Fault.Unless(extent == s_matchModel, MetalReason.Mismatch, (extent, s_matchModel))
                .Map<Work>(_ => WholeSurface(Parameters.NoArguments, "match_solve", extent, [model.Observations], 4096L)),
            Matching.Apply apply =>
                (Fault.Unless(apply.Transfer.Field is Matching.Model, ImagingReason.Unsupported, apply.Transfer.Field),
                    Fault.Unless(
                        apply.Strength is >= 0f and <= 1f && apply.Tone is >= 0f and <= 1f && apply.Color is >= 0f and <= 1f
                        && apply.NeutralProtection is >= 0f and <= 1f && apply.SkinProtection is >= 0f and <= 1f,
                        ImagingReason.Range, apply))
                .Apply(Work (_, _) => Dispatch(new Match_apply {
                    strength = apply.Strength, tone = apply.Tone, color = apply.Color,
                    neutral_protection = apply.NeutralProtection, skin_protection = apply.SkinProtection,
                }, [apply.Source, new PixelPass.Retained(apply.Transfer)], taps: 4L)).As(),
        };

    private static PixelKernel Unary(string entry, long taps) => new(typeof(ShaderCalls).Assembly, entry) { Taps = taps };

    private static Work.Kernel WholeSurface(Parameters parameters, string entry, PixelExtent extent, Seq<PixelPass> arguments, long work)
        => new(parameters.Called(entry) with { GroupLimit = Some(new MTLSize(nint.MaxValue, 1, 1)), Block = (extent.Width, extent.Height), WorkUnits = work }, arguments);

    // --- [ENHANCEMENT]

    private static Fin<Work> Encode(Enhancement field, PixelExtent extent)
        => field switch {
            Enhancement.Guided guide => Guided(guide.Picture, guide.Guide, guide.Radius, guide.Downsample, guide.Epsilon, guide.Luminance, extent),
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

    private static Fin<Work> Guided(PixelPass picture, PixelPass guide, int radius, int downsample, float epsilon, Vector3 luminance, PixelExtent extent)
        => from valid in Fault.Unless(radius > 0 && downsample > 0 && epsilon is > 0f and < float.PositiveInfinity, ImagingReason.Range, (radius, downsample, epsilon))
           let rows = (extent.Height - 1) / downsample + 1
           let width = (extent.Width - 1) / downsample + 1
           from fields in PixelExtent.Validated(width, rows * 4).Bind(TexturePool.Bounded)
           let reach = (int.Min(radius, int.Max(extent.Width, extent.Height)) - 1) / downsample + 1
           let moments = new PixelPass.Kernel(new PixelKernel<Guided_moments>(new Guided_moments {
               rows = (uint)rows, luminance = luminance, external_guide = !ReferenceEquals(picture, guide) ? 1u : 0u,
           }) { Taps = 4 }, [picture, guide], fields)
           let fitted = Seq((Column: 0u, Tolerance: 0f), (Column: 1u, Tolerance: epsilon), (Column: 0u, Tolerance: 0f), (Column: 1u, Tolerance: 0f))
               .Fold(moments, (prior, step) => new PixelPass.Kernel(new PixelKernel<Guided_average>(new Guided_average {
                   radius = (uint)reach, rows = (uint)rows, column = step.Column, tolerance = step.Tolerance,
               }) { Taps = reach + 1L }, [prior], fields))
           select (Work)Dispatch(new Guided_reconstruction {
               rows = (uint)rows,
               luminance = luminance,
           }, [guide, fitted], taps: 4);

    // --- [DEHAZE]

    private static PixelPass Dark(PixelPass picture, Vector3 air, int radius, PixelExtent extent) {
        int first = int.Min(radius, 1);
        PixelPass channel = new PixelPass.Kernel(new PixelKernel<Dark_channel>(new Dark_channel { air = air, stride = first }) { Taps = first is 0 ? 1 : 9 }, [picture], extent);
        return Window(first).Fold(channel, (prior, stride) =>
            new PixelPass.Kernel(new PixelKernel(typeof(ShaderCalls).Assembly, "dark_minimum", BitConverter.GetBytes(stride)) { Taps = 9 }, [prior], extent));

        Seq<int> Window(int covered) {
            int stride = int.Min(2 * covered + 1, radius - covered);
            return stride > 0 ? stride.Cons(Window(covered + stride)) : [];
        }
    }

    // --- [DETAIL_PYRAMID]

    private static Fin<Work> Pyramid(PixelPass picture, Seq<float> gains, float edge, float shadows, float highlights, Vector3 luminance, PixelExtent extent)
        => from valid in Fault.Unless(gains.ForAll(static gain => gain is >= 0f and < float.PositiveInfinity) && edge is > 0f and < float.PositiveInfinity
                && shadows is >= 0f and <= 1f && highlights is >= 0f and <= 1f
                && gains.Count <= BitOperations.Log2((uint)int.Max(extent.Width, extent.Height)), ImagingReason.Range, (gains, edge, shadows, highlights))
           from pyramid in gains.FoldM((Picture: picture, Extent: extent, Levels: Seq<Parameters>()), static (held, gain) =>
               PixelExtent.Validated(int.Max(1, held.Extent.Width / 2), int.Max(1, held.Extent.Height / 2)).Map(size => {
                   PixelPass reduced = new PixelPass.Kernel(s_octave, [held.Picture], size);
                   return (reduced, size, held.Levels.Add(Parameters.Of(bind => new Detail_level { picture = bind(reduced), gain = gain })));
               })).As()
           let parameters = Parameters.Of(new Detail_pyramid {
               edge = edge, shadows = shadows, highlights = highlights, levels = (uint)gains.Count, luminance = luminance,
           }).Record(pyramid.Levels)
           select (Work)Dispatch<Detail_pyramid>(parameters, [picture], 1L + 4L * gains.Count, []);
}
