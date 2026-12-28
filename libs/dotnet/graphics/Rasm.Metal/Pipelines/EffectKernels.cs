using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectKernels {
    private static readonly PixelPass s_black = PixelPass.Table([Vector4.UnitW]).ThrowIfFail();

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
                    marks = style.Marks with {
                        spacing = surface.Spacing,
                        angle = heading,
                        paper = surface.Working.Linear(surface.Print.Paper),
                        ink = surface.Working.Linear(surface.Print.Ink),
                        projection = new metal_print_projection {
                            sharpness = surface.Print.ProjectionSharpness,
                            gamma = surface.Print.ToneGamma,
                            minimum_aspect = surface.Print.MinimumProjectionAspect.Map(static aspect => (float)aspect).IfNone(style.MinimumAspect),
                        },
                    },
                    mark = style.Mark,
                    luminance = surface.Working.Luminance,
                    has_normals = surface.NormalMap.IsSome.Flag,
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
                    lines = new metal_isolines {
                        interval = bands.Contours.Interval, index_every = bands.Contours.IndexEvery, origin = bands.Contours.Origin, width = bands.LineWidth,
                        index_width = bands.IndexWidth, banding = bands.Contours.BandFill, range = new Vector2(bands.Contours.Range.Low, bands.Contours.Range.High), ink = bands.Ink,
                    },
                    channel = (uint)bands.Channel.Key,
                }, [bands.Scalar, bands.LabelMask.IfNone(Clear)], taps: 7L, tables: [ramp]),
        };

    private static Fin<(metal_surface_mark_code Mark, metal_surface_marks Marks, float MinimumAspect)> Styles(SurfacePrint style)
        => style switch {
            SurfacePrint.Hatch {
                Wobble: >= 0f and <= 0.45f, Width: >= 0f and <= 0.5f,
                CrossThreshold: >= 0f and <= 1f, CrossSoftness: >= 0f and <= 1f,
            } hatch =>
                (metal_surface_mark_code.hatch, new metal_surface_marks {
                    wobble = hatch.Wobble, width = hatch.Width, cross_threshold = hatch.CrossThreshold, cross_softness = hatch.CrossSoftness,
                }, 0.25f),
            SurfacePrint.Dots { Contrast: >= 0f and <= float.MaxValue, Radius: >= 0f and <= 0.707107f } dots =>
                (metal_surface_mark_code.dots, new metal_surface_marks { contrast = dots.Contrast, radius = dots.Radius }, 0.15f),
            SurfacePrint.Hatch or SurfacePrint.Dots => Fault.Of(ImagingReason.Range, style),
        };

    // --- [SHADING]

    internal static Fin<Work> Encode(Shading field, PixelExtent extent)
        => field switch {
            Shading.Occlusion occlusion => Occluded(occlusion, extent),
            Shading.Shadow shadow =>
                Dispatch(new Render_shadow {
                    view = shadow.Camera.Metric(),
                    contact = new metal_contact_parameters {
                        bias = (float)shadow.Settings.Bias.Meters,
                        thickness = (float)shadow.Settings.Thickness.Meters,
                        growth = 1f,
                        soft = new Vector2(shadow.Settings.Softness.Near, shadow.Settings.Softness.Far),
                        fade = shadow.Settings.Fade,
                        steps = (uint)shadow.Settings.Steps,
                    },
                    sun = Vector3.Normalize(shadow.Sun),
                    sun_cosine = float.Cos((float)shadow.Settings.Radius.Radians),
                    up = Vector3.Normalize(shadow.Settings.Up),
                    reach = (float)shadow.Settings.Reach.Meters,
                    strength = shadow.Settings.Strength,
                    samples = (uint)shadow.Settings.Samples,
                    seed = unchecked((uint)shadow.Settings.Seed),
                    frame = shadow.Period,
                    grazing = shadow.Settings.Grazing,
                    has_normals = shadow.NormalMap.IsSome.Flag,
                },
                [shadow.PositionMap, shadow.NormalMap.IfNone(shadow.PositionMap), shadow.Input], taps: (long)shadow.Settings.Steps * shadow.Settings.Samples),
        };

    private static Work.Kernel Occluded(Shading.Occlusion pass, PixelExtent extent) {
        AmbientOcclusion settings = pass.Settings;
        PixelPass normals = pass.NormalMap.IfNone(pass.PositionMap);
        PixelPass measured = new PixelPass.Kernel(new PixelKernel<Render_occlusion>(new Render_occlusion {
            view = pass.Camera.Metric(),
            occlusion = new metal_occlusion_parameters {
                radius = (float)settings.Radius.Meters,
                thickness = (float)settings.Thickness.Meters,
                power = settings.Strength,
                slices = (uint)settings.Slices,
                steps = (uint)settings.Steps,
                seed = unchecked((uint)settings.Seed),
                frame = pass.Period,
            },
            has_normals = pass.NormalMap.IsSome.Flag,
        }) { Taps = 2L * settings.Steps * settings.Slices }, [pass.PositionMap, normals], extent);

        return Dispatch(new metal_occlusion_filter {
            smoothing = (float)settings.Smoothing.Meters,
            normal_power = settings.NormalPower,
            stride = (uint)settings.FilterStride,
        }, [measured, pass.PositionMap, pass.Input], taps: 13L);
    }

    // --- [FINISHING]

    internal static Work.Kernel Encode(Finishing field, PixelExtent extent)
        => field switch {
            Finishing.Debanding deband => Dispatch(deband.Parameters(), [deband.Picture], taps: 5),
            Finishing.Antialiasing edges => Antialiased(edges.Parameters(edges.Encoded.Flag), edges, extent),
            Finishing.EncodeGain encode => Dispatch(Gains(encode.Map, encode.Gamut.Luminance), [encode.Standard, encode.Alternate], taps: 2),
            Finishing.DecodeGain decode => Dispatch(Gains(decode.Map).Parameters(decode.Weight, decode.Map.Channels.Map(rgb: 3u, luminance: 1u)), [decode.Standard, decode.Gain], taps: 2),
            Finishing.Leak leak => Dispatch(leak.Settings.Parameters(leak.Color, (float)double.Ieee754Remainder(leak.Settings.Angle.Radians, double.Tau), leak.Time, leak.Exposure),
                [s_black], taps: leak.Settings.Openings),
            Finishing.Engraving engraving => Dispatch(engraving.Parameters(engraving.Relief.Map(static map => map.Kind.Map(height: 1u, normal: 2u)).IfNone(0u)),
                [engraving.Picture, engraving.Palette, engraving.Relief.Map(static map => map.Picture).IfNone(Clear)]),
        };

    private static Work.Kernel Antialiased(Antialias record, Finishing.Antialiasing edges, PixelExtent extent)
        => Dispatch(record, [
            edges.Picture, new PixelPass.Kernel(new PixelKernel<Antialias>(record) { Entry = "antialias_signal" }, [edges.Picture], extent), edges.Protection.IfNone(Clear),
        ], taps: 7L + 4L * edges.Search);

    private static Gain_encode Gains(GainMap map, Vector3 luminance = default) {
        Vector3 Lanes(Vector3 values) => map.Channels.Map(rgb: values, luminance: new Vector3(values.X));
        return new Gain_encode {
            minimum = Lanes(map.MinimumLogGain), maximum = Lanes(map.MaximumLogGain), gamma = Lanes(map.Gamma),
            standard_offset = Lanes(map.StandardOffset), alternate_offset = Lanes(map.AlternateOffset),
            luminance = map.Channels.Map(rgb: Vector3.Zero, luminance: luminance),
        };
    }
}
