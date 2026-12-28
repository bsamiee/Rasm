using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ColorKernels {
    private static readonly ConditionalWeakTable<RampTable, StrongBox<(Picture Colors, Picture Opacity)>> s_ramps = [];
    private static readonly Seq<HueCurveKind> s_hues = toSeq(HueCurveKind.Items.OrderBy(static kind => kind.Code())).Strict();
    private static readonly ConditionalWeakTable<SignalLight, Picture> s_lights = [];
    private static readonly ConditionalWeakTable<object, Picture> s_tables = [];
    private static readonly PixelExtent s_hueTable = PixelExtent.Validated(InternalMetalTypes.imaging_aces_table_width, InternalMetalTypes.imaging_aces_table_rows).ThrowIfFail();
    private static readonly Func<(float Peak, Gamut Limit), (imaging_aces_rendering Rendering, Picture Tables)> s_renderings = memoUnsafe<(float Peak, Gamut Limit), (imaging_aces_rendering Rendering, Picture Tables)>(Rendered);

    // --- [TRANSFORMS]

    internal static Seq<KernelRecord> Encode(ColorTransform transform, Picture input) {
        return transform switch {
            ColorTransform.Cube cube => Call(KernelRecord.Of(bind => new imaging_cube {
                interpolation = cube.Interpolation.Code(), size = (uint)cube.Lattice.Size, domain_minimum = cube.Lattice.DomainMinimum, domain_maximum = cube.Lattice.DomainMaximum,
                lattice = bind(Tabled(cube.Lattice, static lattice => lattice.Data)), kept_tone = cube.KeptTone, kept_color = cube.KeptColor, extended = cube.Extended.Flag,
            })),
            ColorTransform.ChannelCurve curve => Call(KernelRecord.Of(bind => new imaging_channel_curve {
                table = bind(Tabled(curve.Table, static table => table.Data)), domain_minimum = curve.Table.DomainMinimum, domain_maximum = curve.Table.DomainMaximum,
                red = Spanned(curve.Inversion, 0), green = Spanned(curve.Inversion, 1), blue = Spanned(curve.Inversion, 2), length = (uint)curve.Table.Length,
                flags = (curve.Table.HalfDomain ? imaging_channel_curve_flags.imaging_channel_curve_flag_half_domain : imaging_channel_curve_flags.imaging_channel_curve_flag_none)
                    | (curve.Inversion.IsSome ? imaging_channel_curve_flags.imaging_channel_curve_flag_inverted : imaging_channel_curve_flags.imaging_channel_curve_flag_none),
                hue_adjust = curve.HueAdjust.Flag,
            })),
            ColorTransform.Affine affine => Call(KernelRecord.Of(affine.Parameters())),
            ColorTransform.Range range => Call(KernelRecord.Of(range.Parameters())),
            ColorTransform.Log log => Curved(new() { law = shading_transfer_law.logarithmic, logarithm = log.Curve.Parameters() }, log.Inverted),
            ColorTransform.Exponent { Style: var style } exponent => Curved(new() {
                law = shading_transfer_law.power, exponent = exponent.Power, offset = style.HasToe ? exponent.Offset : Vector3.Zero,
                below = style.Mirror ? shading_transfer_below.mirrored : style.PassThru ? shading_transfer_below.kept : shading_transfer_below.continued,
            }, !exponent.Inverted),
            ColorTransform.Cdl cdl => Call(KernelRecord.Of(new imaging_cdl {
                forward = (!cdl.Inverted).Flag, clamps = cdl.Clamps.Flag, slope = Directed(cdl.Inverted, cdl.Slope),
                offset = cdl.Offset, power = Directed(cdl.Inverted, cdl.Power),
                saturation = Directed(cdl.Inverted, new Vector3(cdl.Saturation)).X, luma = ColorTransform.Cdl.Luma,
            })),
            ColorTransform.FixedFunction { Style: var style, Inverted: var inverted } => [
                style.Map(
                    acesFitted: KernelRecord.Of(Stated(ToneCurveRationalPresets.AcesFitted, Toned(inverted))).Called(ShaderFunction.ImagingToneCurveRational),
                    pbrNeutral: KernelRecord.Of(Toned(inverted)).Called(ShaderFunction.ImagingToneCurveNeutral),
                    gamutCheck: new KernelRecord(ShaderFunction.ImagingGamutCheck), negativeDesaturation: new KernelRecord(ShaderFunction.ImagingNegativeDesaturation)),
            ],
            ColorTransform.Transfer { Function: Transfer.Linear } => [],
            ColorTransform.Transfer transfer => Curved(transfer.Function.Parameters(transfer.Working), transfer.Inverted),
            ColorTransform.GamutCompression compression => Call(KernelRecord.Of(new imaging_gamut_compression {
                threshold = compression.Compression.Threshold, scale = compression.Compression.Scale, power = compression.Compression.Power, inverted = compression.Inverted.Flag,
            })),
            ColorTransform.Primary primary => Call(KernelRecord.Of(primary.Parameters(primary.Working.Luminance))),
            ColorTransform.Tone tone => Call(KernelRecord.Of(bind => {
                imaging_grading_settings style = tone.Style.Parameters();
                (Picture table, uint count) = Zones(tone.Zones, style.style);
                return new imaging_tone { zones = bind(table), style = style, zone_count = count };
            })),
            ColorTransform.RgbCurve curve => Call(KernelRecord.Of(bind => new imaging_rgb_curve {
                style = curve.Style.Parameters(), preserve_hue = curve.PreserveHue,
                curves = bind(Knotted([(curve.Red, None), (curve.Green, None), (curve.Blue, None), (curve.Master, None)])),
            })),
            ColorTransform.HueCurve curve => Call(KernelRecord.Of(bind => new imaging_hue_curve {
                style = curve.Style.Parameters(), luminance = curve.Working.Luminance, curves = bind(Knotted(s_hues.Map(kind => (curve.Curves.Find(kind).IfNone([]), kind.Period)))),
            })),
            ColorTransform.HueRange range => [Selective(input, range)],
            ColorTransform.Moves moves => Carried(moves),
            ColorTransform.GamutFit fit => [KernelRecord.Of(new imaging_gamut_fit {
                source = fit.Source.Parameters(), target = fit.Target.Parameters(), onset = fit.Onset, peak = fit.Peak, inverted = fit.Inverted.Flag,
            }).Called(ShaderFunction.ImagingGamutFit)],
            ColorTransform.SelectiveColor selective => Call(KernelRecord.Of(bind => new imaging_selective_color {
                families = selective.Inks.Hues.IsEmpty ? default : bind(Families(selective.Inks.Hues)),
                whites = Ink(selective.Inks.Whites), neutrals = Ink(selective.Inks.Neutrals), blacks = Ink(selective.Inks.Blacks),
                luminance = selective.Working.Luminance, middle = Metering.MiddleGray, reach = selective.Inks.Reach, response = selective.Response, monochrome = selective.Monochrome,
            })),
            ColorTransform.Wheels { Grade: var grade, Working: var working } => Call(KernelRecord.Of(new imaging_wheels {
                global = Wheel(grade.Global), shadows = Wheel(grade.Shadows), midtones = Wheel(grade.Midtones), highlights = Wheel(grade.Highlights),
                shadows_end = grade.ShadowsEnd, highlights_start = grade.HighlightsStart, highlights_end = grade.HighlightsStart + grade.HighlightsWidth,
                luminance = working.Luminance, saturation = new Vector3(grade.ShadowSaturation, grade.MidtoneSaturation, grade.HighlightSaturation),
            })),
            ColorTransform.Ramp ramp => Call(KernelRecord.Of(bind => {
                (Picture colors, Picture opacity) = Ramped(ramp.Colors);
                return new imaging_ramp {
                    luminance = ramp.Working.Luminance,
                    offset = ramp.Colors.Offset,
                    darkest = ramp.Lightness.Low,
                    lightest = ramp.Lightness.High,
                    colors = bind(new Picture.Point(colors, ramp.TableEncoding)),
                    opacity = bind(opacity),
                };
            })),
            ColorTransform.ToneCurve curve => [Shaped(curve, input)],
            ColorTransform.Aces aces => Call(KernelRecord.Of(bind => {
                (imaging_aces_rendering rendering, Picture tables) = s_renderings(((float)aces.Peak.Nits, aces.LimitingGamut));
                return new imaging_aces { tables = bind(tables), rendering = rendering, inverted = aces.Inverted.Flag };
            })),
            ColorTransform.Eetf eetf => Call(KernelRecord.Of(new imaging_eetf {
                source = (float)eetf.Source.Nits, peak = (float)eetf.Peak.Nits, black = eetf.Black, knee_offset = eetf.KneeOffset, white = (float)eetf.White.Nits,
            })),
            ColorTransform.Photoreceptor receptor => Call(KernelRecord.Of(bind => {
                Seq<FrameStatistic> statistics = receptor.Statistics;
                return new imaging_photoreceptor {
                    intensity = receptor.Intensity, has_contrast = receptor.Contrast.IsSome.Flag, contrast = receptor.Contrast.IfNone(0f),
                    light = receptor.Light, chromatic = receptor.Chromatic, luminance = receptor.Working.Luminance,
                    log_mean = Read(FrameStatistic.LogMean), log_maximum = Read(FrameStatistic.LogMaximum),
                    log_minimum = Read(FrameStatistic.LogMinimum), mean_color = Read(FrameStatistic.MeanColor),
                };

                shading_texture_table Read(FrameStatistic statistic) => statistics.Exists(stat => stat.Equals(statistic))
                    ? bind(Statistic(input, statistic, receptor.Working)) : default;
            })),
            ColorTransform.Night { Sight: var sight, Working: var working } => Call(KernelRecord.Of(sight.Parameters(working))),
            ColorTransform.Film film => Call(KernelRecord.Of(bind => new imaging_film { table = bind(film.Table) })),
            ColorTransform.Sequence sequence => sequence.Steps.Bind(step => Encode(step, input)),
        };

        static Seq<KernelRecord> Call(KernelRecord record) => [record];

        static Seq<KernelRecord> Curved(shading_transfer curve, bool inverted) => [KernelRecord.Of(new imaging_transfer { curve = curve, inverted = inverted.Flag }).Called(ShaderFunction.ImagingTransfer)];
    }

    [Description("Colors of a table of a file as texels, folded into rows where they are more than a texture is wide")]
    private static Picture Tabled<T>(T table, Func<T, ReadOnlySpan<float>> colors) where T : class
        => s_tables.GetOrAdd(table, static (held, read) => {
            int count = read((T)held).Length / 3;
            return PixelExtent.Validated(int.Min(count, TexturePool.MaximumExtent), (count - 1) / TexturePool.MaximumExtent + 1).Map(extent => Picture.Of(new PixelFrame(default, extent, extent, new PixelContent.Values(), texels => {
                texels.Clear();
                read((T)held).AsSpan2D(count, 3).CopyTo(texels.AsSpan2D(texels.Length / 4, 4)[..count, ..3]);
            }))).ThrowIfFail();
        }, colors);

    private static (Picture Colors, Picture Opacity) Ramped(RampTable ramp)
        => s_ramps.GetValue(ramp, static held => new((
            Picture.Table([.. held.Samples.Select(static sample => new Vector4(sample.AsVector3(), 1f))]).ThrowIfFail(),
            Picture.Table([.. held.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))]).ThrowIfFail()))).Value;

    private static unsafe (Picture Table, uint Count) Zones(ToneZones tone, imaging_grading_style style) {
        Vector4[] texels = new Vector4[InternalMetalTypes.imaging_tone_table_rows * InternalMetalTypes.imaging_tone_table_width];
        fixed (Vector4* written = texels) {
            uint count = ((delegate* unmanaged<imaging_tone_zones, imaging_grading_style, Vector4*, uint>)BundledNativeLibrary.Export(nameof(Planners.imaging_tone_zones_table)))(
                tone.Parameters(), style, written);
            return (Picture.Table(texels, InternalMetalTypes.imaging_tone_table_width).ThrowIfFail(), count);
        }
    }

    private static Picture Knotted(Seq<(Arr<Vector3> Knots, Option<float> Period)> curves)
        => Rows(curves.Map(static curve => new Vector4(curve.Knots.Length, curve.Period.IfNone(0f), curve.Period.IsSome ? 1f : 0f, 0f)
            .Cons(toSeq(curve.Knots).Map(static knot => new Vector4(knot, 0f)))));

    private static Picture Rows(Seq<Seq<Vector4>> rows) {
        int width = rows.Map(static row => row.Count).Max(1);
        return Picture.Table([.. rows.Bind(row => row + toSeq(Enumerable.Repeat(Vector4.Zero, width - row.Count)))], width).ThrowIfFail();
    }

    private static imaging_monotonic_span Spanned(Option<Seq<(bool Rising, int Start, int End)>> inversion, int channel)
        => inversion.Map(runs => runs[channel]).Map(static span => new imaging_monotonic_span {
            rising = span.Rising.Flag,
            start = span.Start, end = span.End,
        }).IfNone(new imaging_monotonic_span());

    private static imaging_ink_change Ink(InkChange change) => new() { ink = change.Ink, black = change.Black };

    [Description("Density each channel gains by hue. A turn before and after the stated one closes the curves")]
    private static Picture Families(Seq<(float Center, InkChange Change)> hues) {
        Seq<(float Center, InkChange Change)> ordered = toSeq(hues.OrderBy(static hue => hue.Center)).Strict();
        Seq<(float Center, Vector3 Density)> around = Seq(-1f, 0f, 1f).Bind(turn => ordered.Map(hue => (hue.Center + turn, hue.Change.Ink + new Vector3(hue.Change.Black)))).Strict();
        return Knotted(Seq(0, 1, 2).Map<(Arr<Vector3> Knots, Option<float> Period)>(channel => ([.. around.Map(family => new Vector3(family.Center, family.Density[channel], 0f))], Some(0f))));
    }

    private static unsafe (imaging_aces_rendering Rendering, Picture Tables) Rendered((float Peak, Gamut Limit) display) {
        imaging_aces_rendering rendering = ((delegate* unmanaged<float, shading_color_gamut, imaging_aces_rendering>)BundledNativeLibrary.Export(nameof(Planners.imaging_aces_rendering_for)))(
            display.Peak, display.Limit.Parameters());
        return (rendering, KernelRecord.Kernel(rendering, ShaderFunction.ImagingAcesTable).Drawn(s_hueTable));
    }

    internal static packed_float3x3 Packed(this Matrix4x4 rows) => new() { c0 = rows.X.AsVector3(), c1 = rows.Y.AsVector3(), c2 = rows.Z.AsVector3() };

    private static Vector3 Directed(bool inverted, Vector3 factor) => inverted ? Vector3.One / Vector3.MaxNumber(factor, new Vector3(0.01f)) : factor;

    private static Seq<KernelRecord> Carried(ColorTransform.Moves moves) {
        Seq<(Vector3 From, Vector3 To, Vector3 Reach)> held = moves.Colors.Filter(static row => row.From == row.To).Strict();
        return toSeq(moves.Colors.Filter(static row => row.From != row.To).Chunk(int.Max((int)imaging_color_moves_limit.rows - held.Count, 1))).Map(rows => {
            imaging_color_move[] records = [.. (held + toSeq(rows)).Map(static row => new imaging_color_move { from = row.From, to = row.To, reach = row.Reach })];
            return KernelRecord.Of(new imaging_color_moves { count = (uint)records.Length, share = moves.Share }).Joined<imaging_color_move>(records)
                .Called(ShaderFunction.ImagingColorMoves);
        });
    }

    private static KernelRecord Selective(Picture input, ColorTransform.HueRange range) {
        Seq<Mask> windows = range.Qualifier.Selection(range.Style, range.Working);
        KernelRecord graded = KernelRecord.Of(new imaging_selective_grade {
            turn = range.Shift, chroma = range.Saturation, density = range.Density, stops = float.Log2(range.Gain), tint = range.Tint,
            space = range.Perceived ? imaging_hue_space.perceived : imaging_hue_space.hexagonal, shown = range.Isolated ? imaging_selective_view.isolated : imaging_selective_view.graded,
            fields = (!windows.IsEmpty).Flag, light = range.Working.Weights, style = range.Style.Parameters(),
        }).Called(ShaderFunction.ImagingSelectiveGrade);
        return graded with {
            Record = Selections.Chain(input, windows, shading_color_alpha.premultiplied, record: graded.Record.Bytes).ThrowIfFail().Behind(graded.Record.Handles),
        };
    }

    private static Vector3 Wheel(GradingRgbm wheel) => new Vector3(wheel.Red, wheel.Green, wheel.Blue) * wheel.Master;

    private static imaging_tone_curve Toned(bool inverted, float preserveHue = 0f)
        => new() { preserve_hue = preserveHue, peak = 1f, middle_gray = Metering.MiddleGray, inverted = inverted.Flag };

    private static KernelRecord Shaped(ColorTransform.ToneCurve curve, Picture input)
        => (curve.Shape, Toned(curve.Inverted, curve.PreserveHue), input) switch {
            (ToneCurveShape.Sigmoid sigmoid, var tone, _) => KernelRecord.Of(new imaging_tone_curve_sigmoid {
                tone_curve = tone with { peak = sigmoid.White }, offset = sigmoid.Offset, exponent = sigmoid.Exponent, skew = sigmoid.Skew, shown_gray = sigmoid.ShownGray,
            }).Called(ShaderFunction.ImagingToneCurveSigmoid),
            (ToneCurveShape.Segmented segmented, var tone, _) => KernelRecord.Of(segmented.Parameters(tone)).Called(ShaderFunction.ImagingToneCurveSegmented),
            (ToneCurveShape.Drago drago, var tone, var pass) => KernelRecord.Of(bind => {
                (shading_texture_table statistic, float white) = Leveled(drago.White, curve.Working, pass, bind);
                return new imaging_tone_curve_logarithmic { statistic = statistic, tone_curve = tone with { peak = drago.Scale }, white = white, bias = drago.Bias };
            }).Called(ShaderFunction.ImagingToneCurveLogarithmic),
            (ToneCurveShape.Reinhard reinhard, var tone, var pass) => Rational(Stated(ToneCurveRationalPresets.Reinhard, tone), reinhard.White, curve.Working, pass),
            (ToneCurveShape.Hable hable, var tone, var pass) => Rational(
                ToneTypes.imaging_tone_curve_hable(tone, hable.A, hable.B, hable.C, hable.D, hable.E, hable.F, white: 1f), hable.White, curve.Working, pass),
        };

    private static imaging_tone_curve_rational Stated(Preset<imaging_tone_curve_rational> look, imaging_tone_curve tone)
        => look.Value with { tone_curve = tone with { mirrored = look.Value.tone_curve.mirrored } };

    private static KernelRecord Rational(imaging_tone_curve_rational curve, WhiteLevel level, Gamut working, Picture input)
        => KernelRecord.Of(bind => {
            (shading_texture_table statistic, float white) = Leveled(level, working, input, bind);
            return curve with { statistic = statistic, white = white };
        }).Called(ShaderFunction.ImagingToneCurveRational);

    private static (shading_texture_table Statistic, float Value) Leveled(WhiteLevel level, Gamut working, Picture input, Func<Picture, shading_texture_table> bind)
        => level switch {
            float stated => (default, stated),
            FrameStatistic statistic => (bind(Statistic(input, statistic, working)), 0f),
        };

    private static Picture.Measured Statistic(Picture input, FrameStatistic statistic, Gamut working) => new(input, new Measurement.Luminance(statistic) { Working = working });

    // --- [LIGHTS]

    internal static Picture Lit(SignalLight light)
        => s_lights.GetValue(light, static signal => new Picture.Point(Picture.Table([new Vector4(signal.Linear.AsVector3(), 1f)]).ThrowIfFail(), signal.Encoding));

    internal static Picture Table(ReadOnlySpan<Vector4> lights, Transfer signal)
        => Picture.Table(lights).Map(straight => new Picture.Point(straight.Opaque, signal.Encode).WithAlpha(straight)).ThrowIfFail();

    internal static Picture Table(ColorEncoding encoding, params Seq<Unicolour> colors) => Table(colors.Map(encoding.Gamut.Linear).AsSpan(), encoding.Transfer);
}
