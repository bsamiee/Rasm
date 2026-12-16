using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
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
                from valid in Fault.Unless(surface.Print.Spacing is >= 1f and <= float.MaxValue && float.IsFinite(heading),
                    ImagingReason.Range, (surface.Print.Spacing, surface.Print.Angle))
                select (Work)Kernel(
                    new PixelKernel<Surface_print>(new Surface_print {
                        style = new Vector4(surface.Print.Spacing, heading, style.First, style.Second),
                        paper = surface.Working.Linear(surface.Print.Paper),
                        ink = surface.Working.Linear(surface.Print.Ink),
                        cross = style.Cross,
                        luminance = surface.Working.Luminance,
                        dots = style.Dots,
                    }) { Taps = 8L }, [surface.Positions, surface.NormalMap, surface.Light]),
            Drafting.Bands bands =>
                from valid in Fault.Unless(bands.Contours is {
                    Interval: > 0f and < float.PositiveInfinity, IndexEvery: > 0, LineWidth: >= 0f and <= float.MaxValue,
                    IndexWidth: >= 0f and <= float.MaxValue, BandFill: >= 0f and <= 1f,
                } && bands.Channel.Key is >= 0 and <= 3 && float.IsFinite(bands.Contours.Origin)
                    && float.IsFinite(bands.Contours.Range.High - bands.Contours.Range.Low) && bands.Contours.Range is { Low: var low, High: var high } && low < high,
                    ImagingReason.Range, (bands.Contours, bands.Channel))
                from ramp in PixelTable.Row(bands.Ramp.Samples.AsSpan())
                select (Work)Kernel(
                    new PixelKernel<Isoline_band>(new Isoline_band {
                        style = new Vector4(bands.Contours.Interval, bands.Contours.IndexEvery, bands.Contours.LineWidth, bands.Contours.BandFill),
                        range = new Vector2(bands.Contours.Range.Low, bands.Contours.Range.High),
                        ink = bands.Ink,
                        origin = bands.Contours.Origin,
                        channel = (uint)bands.Channel.Key,
                        index_width = bands.Contours.IndexWidth,
                    }) { Tables = [ramp], Taps = 7L }, [bands.Scalar, bands.LabelMask.IfNone(s_clear)]),
        };

    private static Fin<(float First, float Second, Vector2 Cross, uint Dots)> Styles(SurfacePrint style)
        => style switch {
            SurfacePrint.Hatch {
                Wobble: >= 0f and <= 0.45f, Width: >= 0f and <= 0.5f,
                CrossThreshold: >= 0f and <= 1f, CrossSoftness: >= 0f and <= 1f,
            } hatch =>
                (hatch.Wobble, hatch.CrossThreshold, new Vector2(hatch.Width, hatch.CrossSoftness), 0u),
            SurfacePrint.Dots { Contrast: >= 0f and <= float.MaxValue, Radius: >= 0f and <= 0.707107f } dots =>
                (dots.Contrast, dots.Radius, Vector2.Zero, 1u),
            SurfacePrint.Hatch or SurfacePrint.Dots => Fault.Of(ImagingReason.Range, style),
        };

    // --- [SHADING]

    private static Fin<Work> Encode(Shading field, PixelExtent extent)
        => field switch {
            Shading.Positions positions =>
                new Work.Kernel(Parameters.Of(positions.Camera.Parameters).Called(Named(positions)), [positions.Depth]),
            Shading.Occlusion occlusion => Occluded(occlusion, extent),
            Shading.Shadow shadow =>
                Kernel(new PixelKernel<Render_shadow>(new Render_shadow {
                    camera = shadow.Camera.Parameters,
                    sun = new Vector4(Vector3.Normalize(shadow.Sun), float.Cos((float)shadow.Settings.Radius.Radians)),
                    up = new Vector4(Vector3.Normalize(shadow.Settings.Up), 0f),
                    tracing = new Vector4((float)shadow.Settings.Reach.Meters, (float)shadow.Settings.Thickness.Meters,
                        (float)shadow.Settings.Bias.Meters, shadow.Settings.Strength),
                    steps = (uint)shadow.Settings.Steps,
                    samples = (uint)shadow.Settings.Samples,
                }) { Taps = (long)shadow.Settings.Steps * shadow.Settings.Samples }, [shadow.PositionMap, shadow.NormalMap, shadow.Input]),
        };

    private static Work.Kernel Occluded(Shading.Occlusion pass, PixelExtent extent) {
        AmbientOcclusion settings = pass.Settings;
        PixelPass measured = new PixelPass.Kernel(new PixelKernel<Render_occlusion>(new Render_occlusion {
            camera = pass.Camera.Parameters,
            style = new Vector4((float)settings.Radius.Meters, (float)settings.Thickness.Meters, settings.Strength, settings.Slices),
            steps = (uint)settings.Steps,
            seed = unchecked((uint)settings.Seed),
        }) { Taps = 2L * settings.Steps * settings.Slices }, [pass.PositionMap, pass.NormalMap], extent);

        return new Work.Kernel(
            Parameters.Of(new Vector4((float)settings.Smoothing.Meters, settings.NormalPower, settings.FilterStride, 0f)).Called(Named(pass)) with { WorkUnits = 9 },
            [measured, pass.PositionMap, pass.NormalMap, pass.Input]);
    }

    // --- [REPROJECTION]

    private static Fin<Work> Encode(Reprojection field, PixelExtent extent)
        => field switch {
            Reprojection.Relight light when light.Lights.Width is not 3 => Fault.Of(ImagingReason.Miscounted, light.Lights.Width),
            Reprojection.Relight light => Kernel(
                new PixelKernel<Depth_relight>(new Depth_relight {
                    camera = light.Camera.Parameters,
                    lighting = new shader_relight {
                        depth = Depth(light.Discontinuity),
                        shadow_bias = light.ShadowBias,
                        roughness = light.Roughness,
                        prior_illumination = light.PriorIllumination,
                        lights = (uint)(light.Lights.Texels.Length / light.Lights.Width),
                    },
                    has_normals = light.Normal.IsSome.Flag,
                    has_albedo = light.Albedo.IsSome.Flag,
                }) {
                    Tables = [light.Lights],
                    Taps = 4L + light.Lights.Texels.Length / light.Lights.Width * 8L,
                },
                [light.Picture, light.Depth, light.Normal.IfNone(light.Depth), light.Albedo.IfNone(light.Depth)]),
            Reprojection.Blur motion =>
                from valid in Fault.Unless(motion.Tile is > 0 and <= 64 && motion.Taps is > 0 and <= byte.MaxValue
                    && motion.Shutter is >= 0f and <= 1f && motion.Radius is >= 0f and < float.PositiveInfinity
                    && motion.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, motion)
                from tiles in PixelExtent.Validated((extent.Width - 1) / motion.Tile + 1, (extent.Height - 1) / motion.Tile + 1)
                let blur = new Camera_blur_settings {
                    depth = Depth(motion.Discontinuity),
                    shutter = motion.Shutter,
                    reach = 2f * float.Min(motion.Radius, int.Max(extent.Width, extent.Height)),
                    taps = (uint)motion.Taps,
                    tile = (uint)motion.Tile,
                }
                let velocity = new PixelPass.Kernel(
                    new PixelKernel<Camera_velocity>(new Camera_velocity {
                        current = motion.Current.Parameters,
                        previous = motion.Previous.Parameters,
                        blur = blur,
                    }),
                    [motion.Depth], extent)
                let maxima = new PixelPass.Kernel(
                    new PixelKernel<Camera_motion_maximum>(new Camera_motion_maximum { blur = blur }) { Taps = (long)motion.Tile * motion.Tile },
                    [velocity, motion.Depth], tiles)
                select (Work)Kernel(
                    new PixelKernel<Camera_motion_blur>(new Camera_motion_blur { blur = blur }) { Taps = 9L + 3L * motion.Taps },
                    [motion.Picture, velocity, maxima, motion.Depth]),
        };

    private static shader_depth_range Depth(float discontinuity) => new() { discontinuity = discontinuity, direction = 1f, clear = 0f };

    // --- [FINISHING]

    private static Fin<Work> Encode(Finishing field)
        => field switch {
            Finishing.Debanding deband => Kernel(new PixelKernel<Deband>(new Deband {
                radius = deband.Radius,
                threshold = deband.Threshold,
                dither = deband.Dither,
            }) { Taps = 5 }, [deband.Picture]),
            Finishing.Antialiasing edges => Kernel(new PixelKernel<Antialias>(new Antialias {
                luminance = edges.Luminance,
                threshold = edges.Threshold,
                search = (uint)edges.Search,
                encoded = edges.Encoded.Flag,
            }) { Taps = 7L + 4L * edges.Search }, [edges.Picture, edges.Protection.IfNone(s_clear)]),
            Finishing.EncodeGain encode => EncodeGain(encode),
            Finishing.DecodeGain decode => DecodeGain(decode),
            Finishing.Leak leak => Kernel(new PixelKernel<Light_leak>(new Light_leak {
                color = leak.Color,
                angle = leak.Angle,
                time = leak.Time,
                exposure = leak.Strength,
                seed = leak.Seed,
            }), []),
            Finishing.Engraving engraving => Kernel(new PixelKernel<Engraving>(new Engraving {
                angles = engraving.Angles,
                spacing = engraving.Spacing,
                bend = engraving.Bend,
                relief = engraving.Relief.Map(static map => map.Kind.Map(height: 1u, normal: 2u)).IfNone(0u),
            }), [engraving.Picture, engraving.Palette, engraving.Relief.Map(static map => map.Picture).IfNone(s_clear)]),
        };

    private static Work.Kernel EncodeGain(Finishing.EncodeGain encode) {
        GainMap map = encode.Map;
        return Kernel(new PixelKernel<Gain_encode>(new Gain_encode {
            minimum = Lanes(map.Channels, map.MinimumLogGain),
            maximum = Lanes(map.Channels, map.MaximumLogGain),
            gamma = Lanes(map.Channels, map.Gamma),
            standard_offset = Lanes(map.Channels, map.StandardOffset),
            alternate_offset = Lanes(map.Channels, map.AlternateOffset),
            luminance = map.Channels.Map(rgb: Vector3.Zero, luminance: encode.Gamut.Luminance),
        }) { Taps = 2 }, [encode.Standard, encode.Alternate]);
    }

    private static Work.Kernel DecodeGain(Finishing.DecodeGain decode) {
        GainMap map = decode.Map;
        return Kernel(new PixelKernel<Gain_decode>(new Gain_decode {
            minimum = Lanes(map.Channels, map.MinimumLogGain),
            maximum = Lanes(map.Channels, map.MaximumLogGain),
            gamma = Lanes(map.Channels, map.Gamma),
            standard_offset = Lanes(map.Channels, map.StandardOffset),
            alternate_offset = Lanes(map.Channels, map.AlternateOffset),
            weight = decode.Weight,
            channels = map.Channels.Map(rgb: 3u, luminance: 1u),
        }) { Taps = 2 }, [decode.Standard, decode.Gain]);
    }

    private static Vector3 Lanes(GainChannels channels, Vector3 values) => channels.Map(rgb: values, luminance: new Vector3(values.X));

    // --- [MATCHING]

    private static Fin<Work> Encode(Matching field, PixelExtent extent)
        => field switch {
            Matching.Fit fit =>
                from valid in Fault.Unless(
                   extent.Width is >= 2 and <= 128 && extent.Height == extent.Width * extent.Width
                   && fit.Rounds is >= 0 and <= byte.MaxValue && fit.Bins is >= 2 and <= 1024
                   && fit.Samples.Width <= 256 && fit.Samples.Height <= 256,
                   ImagingReason.Range, (extent, fit.Rounds, fit.Bins, fit.Samples))
                from rows in PixelExtent.Validated(fit.Bins, fit.Samples.Height)
                from strip in PixelExtent.Validated(fit.Bins, 1)
                let identity = new PixelPass.Kernel(Unary("match_identity", 1L), [], extent)
                let remapped = Range(0, fit.Rounds).Fold(identity, (current, round) => Iterated(fit, extent, rows, strip, current, (uint)round))
                select (Work)Kernel(Unary("match_smooth", 7L), [remapped]),
            Matching.Apply apply =>
                (Fault.Unless(apply.Table.Field is Matching.Fit, ImagingReason.Unsupported, apply.Table.Field),
                    Fault.Unless(apply.Strength is >= 0f and <= 1f, ImagingReason.Range, apply.Strength))
                .Apply(Work (_, _) => Kernel(new PixelKernel<Match_strength>(new Match_strength { strength = apply.Strength }) { Taps = 2L },
                    [apply.Source, new PixelPass.Retained(apply.Table)])).As(),
        };

    private static PixelPass.Kernel Iterated(Matching.Fit fit, PixelExtent lattice, PixelExtent rows, PixelExtent strip, PixelPass table, uint round) {
        PixelPass observations = new PixelPass.Kernel(new PixelKernel<Match_observations>(new Match_observations {
            round = round, seed = fit.Seed, bins = (uint)fit.Bins,
        }) { Taps = 4L }, [fit.Source, fit.Reference, table], fit.Samples);
        PixelPass prefix = new PixelPass.Kernel(Unary("match_prefix", fit.Samples.Width), [observations], rows);
        PixelPass cdf = new PixelPass.Kernel(Unary("match_distribution", rows.Height), [prefix], strip);
        PixelPass curve = new PixelPass.Kernel(Unary("match_curve", BitOperations.Log2((uint)fit.Bins) + 4L), [cdf], strip);
        return new PixelPass.Kernel(new PixelKernel<Match_iteration>(new Match_iteration { round = round, seed = fit.Seed }) { Taps = 2L }, [table, curve], lattice);
    }

    private static PixelKernel Unary(string entry, long taps) => new(typeof(ShaderCalls).Assembly, entry) { Taps = taps };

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
                        .Map(_ => (PixelPass)new PixelPass.Kernel(new PixelKernel<Depth_haze>(new Depth_haze { density = depth.Density }), [depth.Distances], extent)))
                let refined = haze.RefinementRadius switch {
                    0 => estimate,
                    var radius => new PixelPass.Filtered(estimate, new ImageFilter.Guided(haze.Picture.Straight, 2 * radius + 1, haze.Epsilon)),
                }
                select (Work)Kernel(new PixelKernel<Remove_haze>(new Remove_haze {
                    air = haze.Air, strength = haze.Strength, minimum_transmission = haze.MinimumTransmission,
                }), [haze.Picture, refined]),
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
           select (Work)Kernel(new PixelKernel<Guided_reconstruction>(new Guided_reconstruction {
               rows = (uint)rows,
               luminance = luminance,
           }) { Taps = 4 }, [guide, fitted]);

    // --- [DEHAZE]

    private static PixelPass Dark(PixelPass picture, Vector3 air, int radius, PixelExtent extent) {
        int first = int.Min(radius, 1);
        PixelPass channel = new PixelPass.Kernel(new PixelKernel<Dark_channel>(new Dark_channel { air = air, stride = first }) { Taps = first is 0 ? 1 : 9 }, [picture], extent);
        return Window(first).Fold(channel, (prior, stride) =>
            new PixelPass.Kernel(new PixelKernel<Dark_minimum>(new Dark_minimum { stride = stride }) { Taps = 9 }, [prior], extent));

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
           select (Work)new Work.Kernel(parameters.Called(Named(default(Detail_pyramid))) with { WorkUnits = 1L + 4L * gains.Count }, [picture]);
}
