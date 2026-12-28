using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Metal.Pictures;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectKernels {
    private static readonly Picture s_black = Picture.Table([Vector4.UnitW]).ThrowIfFail();
    private static readonly Picture s_white = Picture.Table([Vector4.One]).ThrowIfFail();

    // --- [DRAFTING]

    internal static Fin<Work> Encode(Drafting field, PixelExtent extent)
        => field switch {
            Drafting.SurfaceMarks surface => Marked(surface),
            Drafting.Bands bands =>
                from valid in Fault.Unless(bands.Contours is {
                    Interval: > 0f and < float.PositiveInfinity, IndexEvery: > 0, BandFill: >= 0f and <= 1f,
                } && bands.LineWidth is >= 0f and <= float.MaxValue && bands.IndexWidth is >= 0f and <= float.MaxValue
                    && bands.Channel.Key is >= 0 and <= 3 && float.IsFinite(bands.Contours.Origin)
                    && float.IsFinite(bands.Contours.Range.High - bands.Contours.Range.Low) && bands.Contours.Range is { Low: var low, High: var high } && low < high,
                    ImagingReason.Range, (bands.Contours, bands.Channel))
                select (Work)Banded(bands, extent),
        };

    private static Work.Kernel Banded(Drafting.Bands bands, PixelExtent extent) {
        ImmutableArray<Vector4> samples = bands.Ramp.Samples;
        Isolines contours = bands.Contours;
        (value_scale across, value_scale up) = (Even(0f, extent.Width), Even(0f, extent.Height));
        return new Work.Kernel(Parameters.Of(new chart_scaled {
            frame = new chart_frame { across = across, up = up, extent = new Vector2(extent.Width, extent.Height), sweep = 1f },
            lattice = new chart_lattice { across = across, up = up, columns = (uint)extent.Width, rows = (uint)extent.Height },
            scale = Even(contours.Range.Low, contours.Range.High) with { origin = contours.Origin, interval = contours.Interval, banding = contours.BandFill },
            lines = new chart_isolines {
                origin = contours.Origin, interval = contours.Interval, every = contours.IndexEvery, widths = new Vector2(bands.LineWidth, bands.IndexWidth), ink = bands.Ink,
            },
            colors = new field_response { knots = new field_knot_rows { count = (uint)samples.Length }, blend = field_blend.linear },
            tones = Vector2.One,
            value = (field_lane)bands.Channel.Key,
            coverage = field_lane.w,
        }).Called("chart_scaled_colors", 12L) with {
            Companion = MemoryMarshal.AsBytes(new ReadOnlySpan<field_knot>([
                .. samples.Select((color, index) => new field_knot { at = index / float.Max(1f, samples.Length - 1f), value = color }),
            ])).ToArray(),
        }, [bands.Scalar, s_white, .. bands.LabelMask.ToSeq()]);

        static value_scale Even(float lowest, float highest) => new() { lowest = lowest, highest = highest, middle = lowest, strength = 1f };
    }

    private static Fin<Work> Marked(Drafting.SurfaceMarks surface)
        => from valid in Fault.Unless(surface.Marks.Count is > 0 and <= (int)InternalMetalTypes.viewport_most_marks
               && surface.Paper is { Unit: > 0f and < float.PositiveInfinity, Least: >= 0f and < float.PositiveInfinity, Growth: >= 2, Aspect: >= 0f and <= 1f, Sharpness: >= 0f and < float.PositiveInfinity, Softness: >= 0f and < float.PositiveInfinity }
               && surface.Gamma > 0f && float.IsFinite(1f / surface.Gamma)
               && surface.Marks.ForAll(static mark => mark.Lines is { Spacing: > 0f, Width: >= 0f and <= 1.414214f, Wander: >= 0f and <= 0.5f, Length: >= 0f and <= 256f }
                   && float.IsFinite((float)mark.Lines.Angle.Radians) && mark.Lines.Dashes.Count <= (int)ShadingTypes.hatch_most_dashes),
               ImagingReason.Range, (surface.Marks, surface.Paper, surface.Gamma))
           select (Work)new Work.Kernel(Parameters.Of(new viewport_marks {
               camera = surface.Camera.Metric(),
               frame = new viewport_plane { origin = surface.Paper.Origin, across = Vector3.Normalize(surface.Paper.Across), up = Vector3.Normalize(surface.Paper.Up) },
               paper = (viewport_paper)surface.Paper.Projection.Key,
               unit = surface.Paper.Unit,
               least = surface.Paper.Least,
               growth = surface.Paper.Growth,
               steps = surface.Paper.Steps.Map(static steps => (float)steps).IfNone(float.PositiveInfinity),
               aspect = surface.Paper.Aspect,
               sharpness = surface.Paper.Sharpness,
               softness = surface.Paper.Softness,
               weights = surface.Tone.Map(static tone => tone.Weights).IfNone(Vector3.UnitX),
               tone = surface.Tone.Map(static tone => new Vector2(tone.Range.Low, tone.Range.High)).IfNone(Vector2.UnitY),
               gamma = surface.Gamma,
               ground = surface.Ground,
               outline = surface.Outline.Map(static line => line.Color).IfNone(Vector4.Zero),
               outline_width = surface.Outline.Map(static line => (uint)int.Clamp(line.Width, 0, 64)).IfNone(0u),
               reach = surface.Reach.Map(static reach => (float)reach.Meters).IfNone(float.PositiveInfinity),
               count = (uint)surface.Marks.Count,
               seed = surface.Seed,
           }).Called("viewport_marked", 12L * surface.Marks.Count) with {
               Companion = MemoryMarshal.AsBytes(new ReadOnlySpan<viewport_mark>([.. surface.Marks.Map(Row)])).ToArray(),
           }, [surface.Positions, surface.Tone.Map(static tone => tone.Picture).IfNone(s_white), .. surface.NormalMap.ToSeq()]);

    private static viewport_mark Row(SurfaceMark mark) {
        HatchLines lines = mark.Lines;
        viewport_mark row = new() {
            family = new hatch_family {
                angle = (float)lines.Angle.Radians, origin = lines.Origin, line = lines.First.Line, repeat = lines.First.Repeat, spacing = lines.Spacing, shift = lines.Shift, pen = lines.Pen, wander = lines.Wander, wave = lines.Wave,
                marks = new Stroke_marks {
                    length = lines.Length, width = lines.Width, onset = lines.Onset, full = lines.Full, breaking = lines.Breaking, jitter = lines.Jitter, shortening = lines.Shortening,
                    thinning = lines.Thinning, unevenness = lines.Unevenness, leaning = (float)lines.Leaning.Radians, pressure = lines.Pressure, taper = lines.Taper,
                },
                dashes = (uint)lines.Dashes.Count,
            },
            ink = mark.Ink,
            material = mark.Material.IfNone((uint)InternalMetalTypes.viewport_every_surface),
            cut = mark.Cut.IfNone((uint)InternalMetalTypes.viewport_every_surface),
        };
        lines.Dashes.AsSpan().CopyTo(row.family.lengths);
        return row;
    }

    // --- [SHADING]

    internal static Fin<Work> Encode(Shading field, PixelExtent extent)
        => field switch {
            Shading.Occlusion occlusion => Occluded(occlusion, extent),
            Shading.Shadow shadow =>
                new Work.Kernel(Parameters.Of(new viewport_shadow {
                    camera = shadow.Camera.Metric(),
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
                    lift = (float)shadow.Settings.Bias.Meters,
                    strength = shadow.Settings.Strength,
                    samples = (uint)shadow.Settings.Samples,
                    seed = unchecked((uint)shadow.Settings.Seed),
                    frame = shadow.Period,
                    grazing = shadow.Settings.Grazing,
                }).Called("viewport_shadowed", (long)shadow.Settings.Steps * shadow.Settings.Samples), [shadow.PositionMap, shadow.Input, .. shadow.NormalMap.ToSeq()]),
        };

    private static Work.Kernel Occluded(Shading.Occlusion pass, PixelExtent extent) {
        AmbientOcclusion settings = pass.Settings;
        viewport_occlusion record = new() {
            camera = pass.Camera.Metric(),
            occlusion = new metal_occlusion_parameters {
                radius = (float)settings.Radius.Meters,
                thickness = (float)settings.Thickness.Meters,
                power = settings.Strength,
                slices = (uint)settings.Slices,
                steps = (uint)settings.Steps,
                seed = unchecked((uint)settings.Seed),
                frame = pass.Period,
            },
            filter = new metal_occlusion_filter {
                smoothing = (float)settings.Smoothing.Meters,
                normal_power = settings.NormalPower,
                stride = (uint)settings.FilterStride,
            },
        };
        Picture measured = new Picture.Kernel(
            new PixelKernel<viewport_occlusion>(record) { Entry = "viewport_occluded", Taps = 2L * settings.Steps * settings.Slices }, [pass.PositionMap, .. pass.NormalMap.ToSeq()], extent);

        return new Work.Kernel(Parameters.Of(record).Called("viewport_occlusion_filtered", 13L), [measured, pass.PositionMap, pass.Input]);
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
        };

    private static Work.Kernel Antialiased(Antialias record, Finishing.Antialiasing edges, PixelExtent extent)
        => Dispatch(record, [
            edges.Picture, new Picture.Kernel(new PixelKernel<Antialias>(record) { Entry = "imaging_antialias_signal" }, [edges.Picture], extent), edges.Protection.IfNone(Clear),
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
