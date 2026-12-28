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
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ColorKernels {
    private static readonly ConditionalWeakTable<RampTable, StrongBox<(Picture Colors, Fin<PixelFrame> Opacity)>> s_ramps = [];
    private static readonly Seq<HueCurveKind> s_hues = toSeq(HueCurveKind.Items.OrderBy(static kind => kind.Code())).Strict();
    private static readonly ConditionalWeakTable<SignalLight, Picture> s_lights = [];
    private static readonly ConditionalWeakTable<object, Fin<PixelFrame>> s_tables = [];
    private static readonly PixelExtent s_hueTable = PixelExtent.Validated(InternalMetalTypes.imaging_aces_table_width, InternalMetalTypes.imaging_aces_table_rows).ThrowIfFail();
    private static readonly Func<(float Peak, Gamut Limit), (Aces_rendering Rendering, Picture Tables)> s_renderings = memoUnsafe<(float Peak, Gamut Limit), (Aces_rendering Rendering, Picture Tables)>(Rendered);

    // --- [TRANSFORMS]

    internal static Seq<KernelRecord> Encode(ColorTransform transform, Picture input) {
        return transform switch {
            ColorTransform.Cube cube => Call(KernelRecord.Of(bind => new Cube_parameters {
                interpolation = cube.Interpolation.Code(), size = (uint)cube.Lattice.Size, domain_minimum = cube.Lattice.DomainMinimum, domain_maximum = cube.Lattice.DomainMaximum,
                lattice = bind(Tabled(cube.Lattice, static lattice => lattice.Data)), kept_tone = cube.KeptTone, kept_color = cube.KeptColor, extended = cube.Extended.Flag,
            })),
            ColorTransform.ChannelCurve curve => Call(KernelRecord.Of(bind => new Channel_curve_parameters {
                table = bind(Tabled(curve.Table, static table => table.Data)), domain_minimum = curve.Table.DomainMinimum, domain_maximum = curve.Table.DomainMaximum,
                red = Spanned(curve.Inversion, 0), green = Spanned(curve.Inversion, 1), blue = Spanned(curve.Inversion, 2), length = (uint)curve.Table.Length,
                flags = (curve.Table.HalfDomain ? Channel_curve_flags.channel_curve_flag_half_domain : Channel_curve_flags.channel_curve_flag_none)
                    | (curve.Inversion.IsSome ? Channel_curve_flags.channel_curve_flag_inverted : Channel_curve_flags.channel_curve_flag_none),
                hue_adjust = curve.HueAdjust.Flag,
            })),
            ColorTransform.Affine affine => Call(KernelRecord.Of(affine.Parameters())),
            ColorTransform.Range range => Call(KernelRecord.Of(range.Parameters())),
            ColorTransform.Log log => Curved(new() { law = shading_transfer_law.logarithmic, logarithm = log.Curve.Parameters() }, log.Inverted),
            ColorTransform.Exponent { Style: var style } exponent => Curved(new() {
                law = shading_transfer_law.power, exponent = exponent.Power, offset = style.HasToe ? exponent.Offset : Vector3.Zero,
                below = style.Mirror ? shading_transfer_below.mirrored : style.PassThru ? shading_transfer_below.kept : shading_transfer_below.continued,
            }, !exponent.Inverted),
            ColorTransform.Cdl cdl => Call(KernelRecord.Of(new Cdl_parameters {
                forward = (!cdl.Inverted).Flag, clamps = cdl.Clamps.Flag, slope = Directed(cdl.Inverted, cdl.Slope),
                offset = cdl.Offset, power = Directed(cdl.Inverted, cdl.Power),
                saturation = Directed(cdl.Inverted, new Vector3(cdl.Saturation)).X, luma = ColorTransform.Cdl.Luma,
            })),
            ColorTransform.FixedFunction { Style: var style } fitted when style == FixedFunctionStyle.AcesFitted => [Rational(new Tone_curve_rational_parameters {
                tone_curve = Toned(fitted.Inverted), exposure = 0.6f, white = 1f, ceiling = 1f,
                numerator = new Vector2(2.51f, 0.03f), denominator = new Vector3(2.43f, 0.59f, 0.14f),
            })],
            ColorTransform.FixedFunction { Style: var style, Inverted: var inverted } => [
                style.Map(
                    acesFitted: new KernelRecord(ShaderFunction.ImagingToneCurveRational), pbrNeutral: KernelRecord.Of(Toned(inverted)).Called(ShaderFunction.ImagingToneCurveNeutral),
                    gamutCheck: new KernelRecord(ShaderFunction.ImagingGamutCheck), negativeDesaturation: new KernelRecord(ShaderFunction.ImagingNegativeDesaturation)),
            ],
            ColorTransform.Transfer { Function: Transfer.Linear } => [],
            ColorTransform.Transfer transfer => Curved(transfer.Function.Parameters(transfer.Working), transfer.Inverted),
            ColorTransform.GamutCompression compression => Call(KernelRecord.Of(new Gamut_compression_parameters {
                threshold = compression.Compression.Threshold, scale = compression.Compression.Scale, power = compression.Compression.Power, inverted = compression.Inverted.Flag,
            })),
            ColorTransform.Primary primary => Call(KernelRecord.Of(primary.Parameters(primary.Working.Luminance))),
            ColorTransform.Tone tone => Call(KernelRecord.Of(bind => {
                Grading_style_parameters style = tone.Style.Parameters();
                (Fin<PixelFrame> table, uint count) = Zones(tone.Zones, style.style);
                return new Tone_parameters { zones = bind(table), style = style, zone_count = count };
            })),
            ColorTransform.RgbCurve curve => Call(KernelRecord.Of(bind => new Rgb_curve_parameters {
                style = curve.Style.Parameters(), preserve_hue = curve.PreserveHue,
                curves = bind(Knotted([(curve.Red, None), (curve.Green, None), (curve.Blue, None), (curve.Master, None)])),
            })),
            ColorTransform.HueCurve curve => Call(KernelRecord.Of(bind => new Hue_curve_parameters {
                style = curve.Style.Parameters(), luminance = curve.Working.Luminance, curves = bind(Knotted(s_hues.Map(kind => (curve.Curves.Find(kind).IfNone([]), kind.Period)))),
            })),
            ColorTransform.HueRange range => [Selective(input, range)],
            ColorTransform.Moves moves => Carried(moves),
            ColorTransform.GamutFit fit => [KernelRecord.Of(new Imaging_gamut_fit {
                source = fit.Source.Parameters(), target = fit.Target.Parameters(), onset = fit.Onset, peak = fit.Peak, inverted = fit.Inverted.Flag,
            }).Called(ShaderFunction.ImagingGamutFit)],
            ColorTransform.SelectiveColor selective => Call(KernelRecord.Of(bind => new Selective_color_parameters {
                families = selective.Inks.Hues.IsEmpty ? default : bind(Families(selective.Inks.Hues)),
                whites = Ink(selective.Inks.Whites), neutrals = Ink(selective.Inks.Neutrals), blacks = Ink(selective.Inks.Blacks),
                luminance = selective.Working.Luminance, middle = Metering.MiddleGray, reach = selective.Inks.Reach, response = selective.Response, monochrome = selective.Monochrome,
            })),
            ColorTransform.Wheels { Grade: var grade, Working: var working } => Call(KernelRecord.Of(new Wheels_parameters {
                global = Wheel(grade.Global), shadows = Wheel(grade.Shadows), midtones = Wheel(grade.Midtones), highlights = Wheel(grade.Highlights),
                shadows_end = grade.ShadowsEnd, highlights_start = grade.HighlightsStart, highlights_end = grade.HighlightsStart + grade.HighlightsWidth,
                luminance = working.Luminance, saturation = new Vector3(grade.ShadowSaturation, grade.MidtoneSaturation, grade.HighlightSaturation),
            })),
            ColorTransform.Ramp ramp => Call(KernelRecord.Of(bind => {
                (Picture colors, Fin<PixelFrame> opacity) = Ramped(ramp.Colors);
                return new Ramp_parameters {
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
                (Aces_rendering rendering, Picture tables) = s_renderings(((float)aces.Peak.Nits, aces.LimitingGamut));
                return new Aces_parameters { tables = bind(tables), rendering = rendering, inverted = aces.Inverted.Flag };
            })),
            ColorTransform.Eetf eetf => Call(KernelRecord.Of(new Eetf_parameters {
                source = (float)eetf.Source.Nits, peak = (float)eetf.Peak.Nits, black = eetf.Black, knee_offset = eetf.KneeOffset, white = (float)eetf.White.Nits,
            })),
            ColorTransform.Photoreceptor receptor => Call(KernelRecord.Of(bind => {
                Seq<FrameStatistic> statistics = receptor.Statistics;
                return new Photoreceptor_parameters {
                    intensity = receptor.Intensity, has_contrast = receptor.Contrast.IsSome.Flag, contrast = receptor.Contrast.IfNone(0f),
                    light = receptor.Light, chromatic = receptor.Chromatic, luminance = receptor.Working.Luminance,
                    log_mean = Read(FrameStatistic.LogMean), log_maximum = Read(FrameStatistic.LogMaximum),
                    log_minimum = Read(FrameStatistic.LogMinimum), mean_color = Read(FrameStatistic.MeanColor),
                };

                metal_table_texture Read(FrameStatistic statistic) => statistics.Exists(stat => stat.Equals(statistic))
                    ? bind(Statistic(input, statistic, receptor.Working)) : default;
            })),
            ColorTransform.Film film => Call(KernelRecord.Of(bind => new Film_parameters { table = bind(film.Table) })),
            ColorTransform.Sequence sequence => sequence.Steps.Bind(step => Encode(step, input)),
        };

        static Seq<KernelRecord> Call(KernelRecord record) => [record];

        static Seq<KernelRecord> Curved(shading_transfer curve, bool inverted) => [KernelRecord.Of(new Imaging_transfer { curve = curve, inverted = inverted.Flag }).Called(ShaderFunction.ImagingTransfer)];
    }

    [Description("Colors of a table of a file as texels, folded into rows where they are more than a texture is wide")]
    private static Fin<PixelFrame> Tabled<T>(T table, Func<T, ReadOnlySpan<float>> colors) where T : class
        => s_tables.GetOrAdd(table, static (held, read) => {
            int count = read((T)held).Length / 3;
            return PixelExtent.Validated(int.Min(count, TexturePool.MaximumExtent), (count - 1) / TexturePool.MaximumExtent + 1).Map(extent => new PixelFrame(default, extent, extent, new PixelContent.Values(), texels => {
                texels.Clear();
                read((T)held).AsSpan2D(count, 3).CopyTo(texels.AsSpan2D(texels.Length / 4, 4)[..count, ..3]);
            }));
        }, colors);

    private static (Picture Colors, Fin<PixelFrame> Opacity) Ramped(RampTable ramp)
        => s_ramps.GetValue(ramp, static held => new(Picture.Table([.. held.Samples.Select(static sample => new Vector4(sample.AsVector3(), 1f))]).Map(colors => (
            colors,
            PixelFrame.Row([.. held.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))], new PixelContent.Values()))).ThrowIfFail())).Value;

    private static unsafe (Fin<PixelFrame> Table, uint Count) Zones(ToneZones tone, Grading_style_code style) {
        Vector4[] texels = new Vector4[InternalMetalTypes.imaging_tone_table_rows * InternalMetalTypes.imaging_tone_table_width];
        fixed (Vector4* written = texels) {
            uint count = ((delegate* unmanaged<imaging_tone_zones, Grading_style_code, Vector4*, uint>)BundledNativeLibrary.Export(nameof(InternalMetalTypes.imaging_tone_zones_table)))(
                new() {
                    blacks = Zone(tone.Blacks), shadows = Zone(tone.Shadows), midtones = Zone(tone.Midtones), highlights = Zone(tone.Highlights), whites = Zone(tone.Whites),
                    contrast = tone.SContrast,
                }, style, written);
            return (PixelFrame.Row(texels, new PixelContent.Values(), InternalMetalTypes.imaging_tone_table_width), count);
        }

        static imaging_tone_zone Zone(GradingRgbmsw zone) => new() { red = zone.Red, green = zone.Green, blue = zone.Blue, master = zone.Master, start = zone.Start, width = zone.Width };
    }

    private static Fin<PixelFrame> Knotted(Seq<(Arr<Vector3> Knots, Option<float> Period)> curves)
        => Rows(curves.Map(static curve => new Vector4(curve.Knots.Length, curve.Period.IfNone(0f), curve.Period.IsSome ? 1f : 0f, 0f)
            .Cons(toSeq(curve.Knots).Map(static knot => new Vector4(knot, 0f)))));

    private static Fin<PixelFrame> Rows(Seq<Seq<Vector4>> rows) {
        int width = rows.Map(static row => row.Count).Max(1);
        return PixelFrame.Row([.. rows.Bind(row => row + toSeq(Enumerable.Repeat(Vector4.Zero, width - row.Count)))], new PixelContent.Values(), width);
    }

    private static Monotonic_span_parameters Spanned(Option<Seq<(bool Rising, int Start, int End)>> inversion, int channel)
        => inversion.Map(runs => runs[channel]).Map(static span => new Monotonic_span_parameters {
            rising = span.Rising.Flag,
            start = span.Start, end = span.End,
        }).IfNone(new Monotonic_span_parameters());

    private static Ink_change Ink(InkChange change) => new() { ink = change.Ink, black = change.Black };

    [Description("Density each channel gains by hue. A turn before and after the stated one closes the curves")]
    private static Fin<PixelFrame> Families(Seq<(float Center, InkChange Change)> hues) {
        Seq<(float Center, InkChange Change)> ordered = toSeq(hues.OrderBy(static hue => hue.Center)).Strict();
        Seq<(float Center, Vector3 Density)> around = Seq(-1f, 0f, 1f).Bind(turn => ordered.Map(hue => (hue.Center + turn, hue.Change.Ink + new Vector3(hue.Change.Black)))).Strict();
        return Knotted(Seq(0, 1, 2).Map<(Arr<Vector3> Knots, Option<float> Period)>(channel => ([.. around.Map(family => new Vector3(family.Center, family.Density[channel], 0f))], Some(0f))));
    }

    private static unsafe (Aces_rendering Rendering, Picture Tables) Rendered((float Peak, Gamut Limit) display) {
        Aces_rendering rendering = ((delegate* unmanaged<float, metal_working_gamut, Aces_rendering>)BundledNativeLibrary.Export(nameof(InternalMetalTypes.imaging_aces_rendering_for)))(
            display.Peak, display.Limit.Parameters());
        return (rendering, KernelRecord.Kernel(rendering, ShaderFunction.ImagingAcesTable).Drawn(s_hueTable));
    }

    internal static metal_packed_float3x3 Packed(this Matrix4x4 rows) => new() { c0 = rows.X.AsVector3(), c1 = rows.Y.AsVector3(), c2 = rows.Z.AsVector3() };

    private static Vector3 Directed(bool inverted, Vector3 factor) => inverted ? Vector3.One / Vector3.MaxNumber(factor, new Vector3(0.01f)) : factor;

    private static Seq<KernelRecord> Carried(ColorTransform.Moves moves) {
        Seq<(Vector3 From, Vector3 To, Vector3 Reach)> held = moves.Colors.Filter(static row => row.From == row.To).Strict();
        return toSeq(moves.Colors.Filter(static row => row.From != row.To).Chunk(int.Max((int)Imaging_color_moves_limit.rows - held.Count, 1))).Map(rows => {
            Imaging_color_move[] records = [.. (held + toSeq(rows)).Map(static row => new Imaging_color_move { from = row.From, to = row.To, reach = row.Reach })];
            return KernelRecord.Of(new Imaging_color_moves { count = (uint)records.Length, share = moves.Share }).Joined<Imaging_color_move>(records)
                .Called(ShaderFunction.ImagingColorMoves);
        });
    }

    private static KernelRecord Selective(Picture input, ColorTransform.HueRange range) {
        Seq<Mask> windows = range.Qualifier.Selection(range.Style, range.Working);
        KernelRecord graded = KernelRecord.Of(new Imaging_selective_grade {
            turn = range.Shift, chroma = range.Saturation, density = range.Density, stops = float.Log2(range.Gain), tint = range.Tint,
            space = range.Perceived ? Imaging_hue_space.perceived : Imaging_hue_space.hexagonal, shown = range.Isolated ? Imaging_selective_view.isolated : Imaging_selective_view.graded,
            fields = (!windows.IsEmpty).Flag, light = new Light_weights { rgb = range.Working.Luminance }, style = range.Style.Parameters(),
        }).Called(ShaderFunction.ImagingSelectiveGrade);
        return graded with {
            Record = Selections.Chain(input, windows, metal_pixel_alpha.premultiplied, record: graded.Record.Bytes).ThrowIfFail().Behind(graded.Record.Handles, static picture => (KernelSource)picture),
        };
    }

    private static Vector3 Wheel(GradingRgbm wheel) => new Vector3(wheel.Red, wheel.Green, wheel.Blue) * wheel.Master;

    private static Tone_curve_parameters Toned(bool inverted, float preserveHue = 0f)
        => new() { preserve_hue = preserveHue, peak = 1f, middle_gray = Metering.MiddleGray, inverted = inverted.Flag };

    private static KernelRecord Shaped(ColorTransform.ToneCurve curve, Picture input)
        => (curve.Shape, Toned(curve.Inverted, curve.PreserveHue), input) switch {
            (ToneCurveShape.Sigmoid sigmoid, var tone, _) => KernelRecord.Of(new Tone_curve_sigmoid_parameters {
                tone_curve = tone with { peak = sigmoid.White }, offset = sigmoid.Offset, exponent = sigmoid.Exponent, skew = sigmoid.Skew, shown_gray = sigmoid.ShownGray,
            }).Called(ShaderFunction.ImagingToneCurveSigmoid),
            (ToneCurveShape.Segmented segmented, var tone, _) => KernelRecord.Of(segmented.Parameters(tone)).Called(ShaderFunction.ImagingToneCurveSegmented),
            (ToneCurveShape.Drago drago, var tone, var pass) => KernelRecord.Of(bind => {
                (metal_table_texture statistic, float white) = Leveled(drago.White, curve.Working, pass, bind);
                return new Tone_curve_logarithmic_parameters { statistic = statistic, tone_curve = tone with { peak = drago.Scale }, white = white, bias = drago.Bias };
            }).Called(ShaderFunction.ImagingToneCurveLogarithmic),
            (ToneCurveShape.Reinhard reinhard, var tone, var pass) => Rational(new Tone_curve_rational_parameters {
                tone_curve = tone with { mirrored = true.Flag }, exposure = 1f, role = Tone_curve_white.bent, ceiling = float.MaxValue, numerator = Vector2.UnitY, denominator = new Vector3(0f, 1f, 1f),
            }, reinhard.White, curve.Working, pass),
            (ToneCurveShape.Hable hable, var tone, var pass) => Rational(new Tone_curve_rational_parameters {
                tone_curve = tone, exposure = 1f, role = Tone_curve_white.scaled, ceiling = float.MaxValue,
                numerator = new Vector2(hable.A * (1f - hable.E / hable.F), hable.B * (hable.C - hable.E / hable.F)), denominator = new Vector3(hable.A, hable.B, hable.D * hable.F),
            }, hable.White, curve.Working, pass),
        };

    private static KernelRecord Rational(Tone_curve_rational_parameters curve) => KernelRecord.Of(curve).Called(ShaderFunction.ImagingToneCurveRational);

    private static KernelRecord Rational(Tone_curve_rational_parameters curve, WhiteLevel level, Gamut working, Picture input)
        => KernelRecord.Of(bind => {
            (metal_table_texture statistic, float white) = Leveled(level, working, input, bind);
            return curve with { statistic = statistic, white = white };
        }).Called(ShaderFunction.ImagingToneCurveRational);

    private static (metal_table_texture Statistic, float Value) Leveled(WhiteLevel level, Gamut working, Picture input, Func<KernelSource, metal_table_texture> bind)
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
