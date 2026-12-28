using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using static Rasm.Metal.Pipelines.KernelPrograms;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectKernels {
    private static readonly PixelPass s_black = PixelPass.Table([Vector4.UnitW]).ThrowIfFail();
    private static readonly PixelPass s_white = PixelPass.Table([Vector4.One]).ThrowIfFail();

    // --- [DRAFTING]

    internal static Fin<Work> Encode(Drafting field)
        => field switch {
            Drafting.SurfaceMarks surface => Marked(surface),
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
                angle = (float)lines.Angle.Radians, origin = lines.Origin, spacing = lines.Spacing, shift = lines.Shift, pen = lines.Pen, wander = lines.Wander, wave = lines.Wave,
                marks = new Stroke_marks {
                    length = lines.Length, width = lines.Width, onset = lines.Onset, full = lines.Full, breaking = lines.Breaking, jitter = lines.Jitter, shortening = lines.Shortening,
                    thinning = lines.Thinning, taper = lines.Taper,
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
