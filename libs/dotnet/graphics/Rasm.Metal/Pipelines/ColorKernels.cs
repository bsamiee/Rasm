using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using MathNet.Numerics.RootFinding;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Wacton.Unicolour;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AcesTables {
    private const int Hues = 360;
    private const float ReferenceLuminance = 100f;
    private const float TonescaleContrast = 1.15f;
    private const float TonescaleFlare = 0.04f;

    private static readonly PixelExtent s_extent = PixelExtent.Validated(Hues + 1, 2).ThrowIfFail();
    private static readonly ConditionalWeakTable<AcesRendering, StrongBox<(Aces_rendering Record, Picture Texture)>> s_rendering = [];

    internal static KernelRecord Encode(ColorTransform.Aces aces) {
        (Aces_rendering record, Picture texture) = s_rendering.GetValue(aces.Rendering, static rendering => {
            Aces_rendering coefficients = Coefficients(rendering);
            return new((coefficients, PixelKernel.Of(coefficients).Drawn(s_extent)));
        }).Value;
        return KernelRecord.Of(bind => new Aces_parameters {
            tables = bind(texture),
            rendering = record,
            inverted = aces.Inverted.Flag,
        });
    }

    private static Aces_rendering Coefficients(AcesRendering rendering) {
        const float Field = 5f * ReferenceLuminance;
        const float Adapted = (Field + 1f) * (Field + 1f);
        const float K4 = 1f / (Adapted * Adapted);
        const float C = 4f * ReferenceLuminance * 43f * 0.9f;
        const float Background = 20f;
        const float SurroundC = 0.59f;
        const float GrayLuminance = 10.013f;
        const float GrayShift = 0.14f;
        const float RoofLow = 128f;
        const float RoofHigh = 896f;
        const float St2084Peak = 10000f;
        const float ChromaCompress = 2.4f;
        const float ChromaExpand = 1.3f;
        const float ChromaCompressFactor = 3.3f;
        const float ChromaExpandFactor = 0.69f;
        const float ChromaExpandThreshold = 0.5f;
        const float FocusDistance = 1.35f;
        const float FocusScaling = 1.75f;

        float adaptation = 0.2f * K4 * Field + 0.1f * (1f - K4) * (1f - K4) * float.Cbrt(Field);
        float white = Compressed(adaptation);
        float gamma = SurroundC * (1.48f + float.Sqrt(Background / ReferenceLuminance));

        float Lightness(float luminance) => float.CopySign(ReferenceLuminance * float.Pow(Compressed(float.Abs(luminance) * adaptation / ReferenceLuminance) / white, gamma), luminance);

        float a = 1f / ((2f + 1f + 1f / 20f) * white);
        Matrix4x4 aabFromCone = Matrix4x4.Create(
            new Vector4(2f * a, C, C / 9f, 0f),
            new Vector4(a, -12f / 11f * C, C / 9f, 0f),
            new Vector4(a / 20f, C / 11f, -2f / 9f * C, 0f),
            Vector4.UnitW);

        float peak = (float)rendering.Peak.Nits;
        float ceiling = peak / ReferenceLuminance;
        float hit = float.Lerp(RoofLow, RoofHigh, float.Log(ceiling) / float.Log(St2084Peak / ReferenceLuminance));
        static float Unflared(float value) => 0.5f * (value + float.Sqrt(value * (value + 4f * TonescaleFlare)));
        float m1 = Unflared(ceiling);
        float reach = hit / m1;
        float gray = GrayLuminance / ReferenceLuminance * (1f + float.Log2(ceiling) * GrayShift);
        float lifted = float.Pow(Unflared(gray) / (m1 / float.Pow(reach / (reach + 1f), TonescaleContrast)), 1f / TonescaleContrast);
        float weight = Metering.MiddleGray / (m1 * lifted / (1f - lifted));
        float u2 = float.Pow(reach / (reach + weight), TonescaleContrast);
        float logPeak = float.Log10(ceiling);
        float limitJ = Lightness(peak);
        float forwardLimit = 8f * hit;
        Matrix4x4 reachToCone = AcesRendering.ReachToCone * adaptation;
        Matrix4x4 limitToCone = rendering.LimitToCone * adaptation;

        Vector3 Opponent(Matrix4x4 toCone, Vector3 rgb) {
            Vector3 cone = Vector3.TransformNormal(rgb, toCone);
            return Vector3.TransformNormal(new Vector3(Compressed(cone.X), Compressed(cone.Y), Compressed(cone.Z)), aabFromCone);
        }

        float HueOf(Matrix4x4 toCone, Vector3 rgb)
            => Opponent(toCone, rgb) switch {
                { X: <= 0f } => 0f,
                var aab => (float.Atan2Pi(aab.Z, aab.Y) * (Hues / 2f)) switch { < 0f and var hue => (hue + Hues) % Hues, var hue => hue },
            };

        float achromatic = float.Pow(limitJ / ReferenceLuminance, 1f / gamma);
        Vector3[] corners = [Vector3.UnitX, new(1f, 1f, 0f), Vector3.UnitY, new(0f, 1f, 1f), Vector3.UnitZ, new(1f, 0f, 1f)];
        double Margin(Vector3 corner, double scale) => Opponent(reachToCone, corner * (float)scale).X - achromatic;
        Vector3 Reached(Vector3 corner) => corner * (Margin(corner, forwardLimit) < 0d ? forwardLimit : (float)Brent.FindRoot(scale => Margin(corner, scale), 0d, forwardLimit, 1e-6, 100));
        float[] sorted = [.. corners.SelectMany(corner => new[] {
            HueOf(reachToCone, Reached(corner)),
            HueOf(limitToCone, corner * ceiling),
        }).Distinct().Order()];
        Seq<int> counts = toSeq(sorted).Fold(Seq<int>(), (held, hue) => held.Add(int.Clamp(
            (int)float.Round(hue, MidpointRounding.AwayFromZero), held.IsEmpty ? hue is 0f ? 0 : 1 : held[^1] + 1, Hues - sorted.Length + held.Count)));

        Aces_rendering result = new() {
            aab_from_cone = Packed(aabFromCone),
            cone_from_aab = new() { c0 = new Vector3(460f / (1403f * a)), c1 = new Vector3(451f, -891f, -220f) / (1403f * C), c2 = new Vector3(288f, -261f, -6300f) / (1403f * C) },
            reach_to_cone = Packed(reachToCone),
            reach_from_cone = Packed(AcesRendering.ReachFromCone * (1f / adaptation)),
            limit_to_cone = Packed(limitToCone),
            limit_from_cone = Packed(rendering.LimitFromCone * (1f / adaptation)),
            adaptation = adaptation,
            white = white,
            gamma = gamma,
            ceiling = ceiling,
            forward_limit = forwardLimit,
            inverse_limit = ceiling / u2,
            s2 = weight * m1,
            m2 = m1 / u2,
            limit_j = limitJ,
            mid_j = Lightness(gray * ReferenceLuminance),
            saturation = float.Max(0.2f, ChromaExpand - ChromaExpand * ChromaExpandFactor * logPeak),
            saturation_threshold = ChromaExpandThreshold / peak,
            compression = ChromaCompress + ChromaCompress * ChromaCompressFactor * logPeak,
            chroma_scale = float.Pow(0.03379f * peak, 0.30596f) - 0.45135f,
            focus_distance = FocusDistance + FocusDistance * FocusScaling * logPeak,
            lower_hull_gamma_inverse = 1f / (1.14f + 0.07f * logPeak),
            nominal_length = (uint)sorted.Length,
        };
        sorted.CopyTo(result.nominal_hues);
        counts.AsSpan().CopyTo(result.nominal_counts);
        return result;
    }

    private static float Compressed(float value) {
        const float ConeExponent = 0.42f;
        const float ConeOffset = 0.2713f * ReferenceLuminance;
        float response = float.Pow(float.Abs(value), ConeExponent);
        return float.CopySign(response / (ConeOffset + response), value);
    }

    internal static metal_packed_float3x3 Packed(this Matrix4x4 rows) => new() { c0 = rows.X.AsVector3(), c1 = rows.Y.AsVector3(), c2 = rows.Z.AsVector3() };
}

internal static class ColorKernels {
    private static readonly ConditionalWeakTable<RampTable, StrongBox<(Picture Colors, Fin<PixelTable> Opacity)>> s_ramps = [];
    private static readonly Seq<HueCurveKind> s_hues = toSeq(HueCurveKind.Items.OrderBy(static kind => kind.Code())).Strict();
    private static readonly ConditionalWeakTable<SignalLight, Picture> s_lights = [];
    private static readonly LogCurve s_acesCc = new(2f, new(1f / 17.52f), new(9.72f / 17.52f), Vector3.One, Vector3.Zero);

    // --- [TRANSFORMS]

    internal static Seq<KernelRecord> Encode(ColorTransform transform, Picture input) {
        return transform switch {
            ColorTransform.Cube cube => Call(KernelRecord.Of(bind => new Cube_parameters {
                interpolation = cube.Interpolation.Code(), size = (uint)cube.Lattice.Size, domain_minimum = cube.Lattice.DomainMinimum, domain_maximum = cube.Lattice.DomainMaximum,
                lattice = bind(cube.Lattice), kept_tone = cube.KeptTone, kept_color = cube.KeptColor, extended = cube.Extended.Flag,
            })),
            ColorTransform.ChannelCurve curve => Call(KernelRecord.Of(bind => new Channel_curve_parameters {
                table = bind(curve.Table), domain_minimum = curve.Table.DomainMinimum, domain_maximum = curve.Table.DomainMaximum,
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
                    acesFitted: new KernelRecord(ShaderFunction.ToneCurveRational), pbrNeutral: KernelRecord.Of(Toned(inverted)).Called(ShaderFunction.PbrNeutral),
                    gamutCheck: new KernelRecord(ShaderFunction.GamutCheck), negativeDesaturation: new KernelRecord(ShaderFunction.NegativeDesaturation)),
            ],
            ColorTransform.Transfer { Function: Transfer.Linear } => [],
            ColorTransform.Transfer transfer => Curved(Curve(transfer.Function, transfer.Working), transfer.Inverted),
            ColorTransform.GamutCompression compression => Call(KernelRecord.Of(new Gamut_compression_parameters {
                threshold = compression.Compression.Threshold, scale = compression.Compression.Scale, power = compression.Compression.Power, inverted = compression.Inverted.Flag,
            })),
            ColorTransform.Primary primary => Call(KernelRecord.Of(primary.Correction.Parameters(primary.Working.Luminance))),
            ColorTransform.Tone tone => Call(KernelRecord.Of(bind => {
                Grading_style_parameters style = tone.Style.Parameters();
                (Fin<PixelTable> table, uint count) = Zones(tone.Zones, style.style);
                return new Tone_parameters { zones = bind(table), style = style, zone_count = count };
            })),
            ColorTransform.RgbCurve curve => Call(KernelRecord.Of(bind => new Rgb_curve_parameters {
                style = curve.Style.Parameters(), preserve_hue = curve.PreserveHue,
                curves = bind(Knotted([Some(curve.Red), Some(curve.Green), Some(curve.Blue), Some(curve.Master)])),
            })),
            ColorTransform.HueCurve curve => Call(KernelRecord.Of(bind => new Hue_curve_parameters {
                style = curve.Style.Parameters(), luminance = curve.Working.Luminance, curves = bind(Knotted(s_hues.Map(kind => curve.Curves.Find(kind)))),
            })),
            ColorTransform.HueRange range => [Selective(input, range.Qualifier, range.Style, range.Working, new Imaging_selective_grade {
                turn = range.Shift, chroma = range.Saturation, density = range.Density, stops = float.Log2(range.Gain), tint = range.Tint,
                space = range.Perceived ? Imaging_hue_space.perceived : Imaging_hue_space.hexagonal,
                shown = range.Isolated ? Imaging_selective_view.isolated : Imaging_selective_view.graded,
            })],
            ColorTransform.HueWeight weight => [Selective(input, weight.Qualifier, weight.Style, weight.Working, new Imaging_selective_grade { chroma = 1f, shown = Imaging_selective_view.matte })],
            ColorTransform.Moves moves => Carried(moves),
            ColorTransform.GamutFit fit => [KernelRecord.Of(new Imaging_gamut_fit {
                source = fit.Source.Parameters(), target = fit.Target.Parameters(), onset = fit.Onset, peak = fit.Peak, inverted = fit.Inverted.Flag,
            }).Called(ShaderFunction.ImagingGamutFit)],
            ColorTransform.SelectiveColor selective => Call(KernelRecord.Of(bind => new Selective_color_parameters {
                families = selective.Inks.Hues.IsEmpty ? default : bind(Families(selective.Inks.Hues)), count = (uint)selective.Inks.Hues.Count,
                whites = Ink(selective.Inks.Whites), neutrals = Ink(selective.Inks.Neutrals), blacks = Ink(selective.Inks.Blacks),
                luminance = selective.Working.Luminance, middle = Metering.MiddleGray, reach = selective.Inks.Reach, response = selective.Response, monochrome = selective.Monochrome,
            })),
            ColorTransform.Wheels wheels => Call(KernelRecord.Of(new Wheels_parameters {
                global = Wheel(wheels.Controls.Global), shadows = Wheel(wheels.Controls.Shadows),
                midtones = Wheel(wheels.Controls.Midtones), highlights = Wheel(wheels.Controls.Highlights),
                shadows_end = wheels.Controls.ShadowsEnd, highlights_start = wheels.Controls.HighlightsStart,
                highlights_end = wheels.Controls.HighlightsStart + wheels.Controls.HighlightsWidth,
                luminance = wheels.Working.Luminance,
                saturation = new Vector3(wheels.Controls.ShadowSaturation, wheels.Controls.MidtoneSaturation, wheels.Controls.HighlightSaturation),
            })),
            ColorTransform.Ramp ramp => Call(KernelRecord.Of(bind => {
                (Picture colors, Fin<PixelTable> opacity) = Ramped(ramp.Colors);
                return new Ramp_parameters {
                    luminance = ramp.Working.Luminance,
                    offset = ramp.Colors.Sampling.Offset,
                    darkest = ramp.Lightness.Low,
                    lightest = ramp.Lightness.High,
                    colors = bind(new Picture.Point(colors, ramp.TableEncoding)),
                    opacity = bind(opacity),
                };
            })),
            ColorTransform.ToneCurve curve => [Shaped(curve, input)],
            ColorTransform.Aces aces => [AcesTables.Encode(aces)],
            ColorTransform.Eetf eetf => Call(KernelRecord.Of(new Eetf_parameters {
                source = (float)eetf.Source.Nits, peak = (float)eetf.Peak.Nits, black = eetf.Black, knee_offset = eetf.KneeOffset, signal = eetf.Signal.Range.Parameters(),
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

    internal static shading_transfer Curve(Transfer function, Gamut working)
        => function switch {
            Transfer.Linear => default,
            Transfer.Gamma gamma => new() { law = shading_transfer_law.power, exponent = new(gamma.Exponent), offset = new(gamma.Offset) },
            Transfer.Pq pq => new() { law = shading_transfer_law.pq, range = pq.Range.Parameters() },
            Transfer.Hlg hlg => new() { law = shading_transfer_law.hlg, range = hlg.Range.Parameters(), black = (float)hlg.Range.MinLuminance, luminance = working.Luminance },
            Transfer.AcesCc => new() {
                law = shading_transfer_law.logarithmic, below = shading_transfer_below.clipped, greatest = (float)Half.MaxValue, logarithm = s_acesCc.Parameters(),
                segment = shading_transfer_segment.logarithmic, joint = float.ScaleB(1f, -15),
                lower = (s_acesCc with { LinSideSlope = new(0.5f), LinSideOffset = new(float.ScaleB(1f, -16)) }).Parameters(),
            },
            Transfer.Log log => log.Lower.Fold(new shading_transfer { law = shading_transfer_law.logarithmic, logarithm = log.Curve.Parameters() }, static (curve, segment) => segment switch {
                LowerSegment.Logarithmic lower => curve with { segment = shading_transfer_segment.logarithmic, joint = lower.Joint, lower = lower.Curve.Parameters() },
                LowerSegment.Power lower => curve with { segment = shading_transfer_segment.power, joint = lower.Joint, power = new(lower.Scale, lower.Shift, lower.Exponent) },
            }),
        };

    private static (Picture Colors, Fin<PixelTable> Opacity) Ramped(RampTable ramp)
        => s_ramps.GetValue(ramp, static held => new(Picture.Table([.. held.Samples.Select(static sample => new Vector4(sample.AsVector3(), 1f))]).Map(colors => (
            colors,
            PixelTable.Row([.. held.Samples.Select(static sample => new Vector4(sample.W, 0f, 0f, 0f))]))).ThrowIfFail())).Value;

    private static unsafe (Fin<PixelTable> Table, uint Count) Zones(GradingTone tone, Grading_style_code style) {
        Vector4[] texels = new Vector4[InternalMetalTypes.imaging_tone_table_rows * InternalMetalTypes.imaging_tone_table_width];
        fixed (Vector4* written = texels) {
            uint count = ((delegate* unmanaged<imaging_tone_zones, Grading_style_code, Vector4*, uint>)BundledNativeLibrary.Export(nameof(InternalMetalTypes.imaging_tone_zones_table)))(
                new() {
                    blacks = Zone(tone.Blacks), shadows = Zone(tone.Shadows), midtones = Zone(tone.Midtones), highlights = Zone(tone.Highlights), whites = Zone(tone.Whites),
                    contrast = tone.SContrast,
                }, style, written);
            return (PixelTable.Validated([.. texels], InternalMetalTypes.imaging_tone_table_width), count);
        }

        static imaging_tone_zone Zone(GradingRgbmsw zone) => new() { red = zone.Red, green = zone.Green, blue = zone.Blue, master = zone.Master, start = zone.Start, width = zone.Width };
    }

    private static Fin<PixelTable> Knotted(Seq<Option<CurveKnots>> curves) => Rows(curves.Map(Knots));

    private static Seq<Vector4> Knots(Option<CurveKnots> knots)
        => knots.Match(
            Some: static curve => new Vector4(curve.X.Length, curve.Period.IfNone(0f), curve.Period.IsSome ? 1f : 0f, 0f)
                .Cons(toSeq(Range(0, curve.X.Length)).Map(knot => new Vector4(curve.X[knot], curve.Y[knot], curve.Slopes[knot], 0f))),
            None: static () => Seq(Vector4.Zero));

    private static Fin<PixelTable> Rows(Seq<Seq<Vector4>> rows) {
        int width = rows.Map(static row => row.Count).Max(1);
        return PixelTable.Validated([.. rows.Bind(row => row + toSeq(Enumerable.Repeat(Vector4.Zero, width - row.Count)))], width);
    }

    private static Monotonic_span_parameters Spanned(Option<Seq<(bool Rising, int Start, int End)>> inversion, int channel)
        => inversion.Map(runs => runs[channel]).Map(static span => new Monotonic_span_parameters {
            rising = span.Rising.Flag,
            start = span.Start, end = span.End,
        }).IfNone(new Monotonic_span_parameters());

    private static Ink_change Ink(InkChange change) => new() { ink = change.Ink, black = change.Black };

    private static Fin<PixelTable> Families(Seq<(float Center, InkChange Change)> hues) {
        Seq<(float Center, InkChange Change)> ordered = toSeq(hues.OrderBy(static hue => hue.Center)).Strict();
        return PixelTable.Validated([.. ordered.Map(static hue => new Vector4(hue.Change.Ink, hue.Change.Black)), .. ordered.Map(static hue => new Vector4(hue.Center, 0f, 0f, 0f))], ordered.Count);
    }

    private static Vector3 Directed(bool inverted, Vector3 factor) => inverted ? Vector3.One / Vector3.MaxNumber(factor, new Vector3(0.01f)) : factor;

    private static Seq<KernelRecord> Carried(ColorTransform.Moves moves) {
        Seq<(Vector3 From, Vector3 To, Vector3 Reach)> held = moves.Colors.Filter(static row => row.From == row.To).Strict();
        return toSeq(moves.Colors.Filter(static row => row.From != row.To).Chunk(int.Max((int)Imaging_color_moves_limit.rows - held.Count, 1))).Map(rows => {
            Imaging_color_move[] records = [.. (held + toSeq(rows)).Map(static row => new Imaging_color_move { from = row.From, to = row.To, reach = row.Reach })];
            return KernelRecord.Of(new Imaging_color_moves { count = (uint)records.Length, share = moves.Share }).Joined<Imaging_color_move>(records)
                .Called(ShaderFunction.ImagingColorMoves);
        });
    }

    private static KernelRecord Selective(Picture input, HueRange range, GradingStyle style, Gamut working, Imaging_selective_grade grade) {
        bool encoded = style.Encoding.IsSome;
        Seq<Mask> windows = Seq(
            Window(new MaskKey(imaging_measure.hue), range.Center.X, range.Width.X, range.Softness.X),
            Window(new MaskKey(encoded ? imaging_measure.relative_colorfulness : imaging_measure.colorfulness), range.Center.Y, range.Width.Y, range.Softness.Y, scale: 1f / style.SaturationScale),
            Window(new MaskKey(imaging_measure.light) { Stops = encoded }, range.Center.Z, range.Width.Z, range.Softness.Z, offset: encoded ? float.Log2(Metering.MiddleGray) : 0f))
            .Somes().Map(key => new Mask(MaskOperation.Multiply, key with { Axis = working.Luminance }, None, Inverted: false)).Strict();
        KernelRecord graded = KernelRecord.Of(grade with { fields = (!windows.IsEmpty).Flag, light = new Light_weights { rgb = working.Luminance }, style = style.Parameters() })
            .Called(ShaderFunction.ImagingSelectiveGrade);
        return graded with {
            Record = Selections.Chain(input, windows, metal_pixel_alpha.premultiplied, record: graded.Record.Bytes).ThrowIfFail().Behind(graded.Record.Handles, static picture => (KernelSource)picture),
        };

        static Option<MaskKey> Window(MaskKey key, float center, float width, float softness, float scale = 1f, float offset = 0f)
            => float.IsPositiveInfinity(width) ? None : key with {
                Levels = Some(new LevelRange((center - (width + softness) * 0.5f) * scale + offset, (center + (width + softness) * 0.5f) * scale + offset)),
                Softness = softness * 0.5f * scale,
            };
    }

    private static Vector3 Wheel(GradingRgbm wheel) => new Vector3(wheel.Red, wheel.Green, wheel.Blue) * wheel.Master;

    private static Tone_curve_parameters Toned(bool inverted, float preserveHue = 0f)
        => new() { preserve_hue = preserveHue, peak = 1f, middle_gray = Metering.MiddleGray, inverted = inverted.Flag };

    private static KernelRecord Shaped(ColorTransform.ToneCurve curve, Picture input)
        => (curve.Shape, Toned(curve.Inverted, curve.PreserveHue), input) switch {
            (ToneCurveShape.Sigmoid sigmoid, var tone, _) => KernelRecord.Of(new Tone_curve_sigmoid_parameters {
                tone_curve = tone with { peak = sigmoid.White }, offset = sigmoid.Offset, exponent = sigmoid.Exponent, skew = sigmoid.Skew, shown_gray = Metering.MiddleGray,
            }).Called(ShaderFunction.ToneCurveSigmoid),
            (ToneCurveShape.Peak peak, var tone, _) => KernelRecord.Of(new Tone_curve_sigmoid_parameters {
                tone_curve = tone with { peak = peak.White }, exponent = peak.Contrast * peak.White / (peak.White - peak.ShownGray), skew = 1f, shown_gray = peak.ShownGray,
            }).Called(ShaderFunction.ToneCurveSigmoid),
            (ToneCurveShape.Segmented segmented, var tone, _) => KernelRecord.Of(segmented.Parameters(tone)).Called(ShaderFunction.ToneCurveSegmented),
            (ToneCurveShape.Drago drago, var tone, var pass) => KernelRecord.Of(bind => {
                (metal_table_texture statistic, float white) = Leveled(drago.White, curve.Working, pass, bind);
                return new Tone_curve_logarithmic_parameters { statistic = statistic, tone_curve = tone with { peak = drago.Scale }, white = white, bias = drago.Bias };
            }).Called(ShaderFunction.ToneCurveLogarithmic),
            (ToneCurveShape.Reinhard, var tone, _) => Rational(Reinhard(tone) with { white = float.PositiveInfinity }),
            (ToneCurveShape.ReinhardExtended extended, var tone, var pass) => Rational(Reinhard(tone), extended.White, curve.Working, pass),
            (ToneCurveShape.Hable hable, var tone, var pass) => Rational(new Tone_curve_rational_parameters {
                tone_curve = tone, exposure = 1f, role = Tone_curve_white.scaled, ceiling = float.MaxValue,
                numerator = new Vector2(hable.A * (1f - hable.E / hable.F), hable.B * (hable.C - hable.E / hable.F)), denominator = new Vector3(hable.A, hable.B, hable.D * hable.F),
            }, hable.White, curve.Working, pass),
        };

    private static Tone_curve_rational_parameters Reinhard(Tone_curve_parameters tone)
        => new() { tone_curve = tone with { mirrored = true.Flag }, exposure = 1f, role = Tone_curve_white.bent, ceiling = float.MaxValue, numerator = Vector2.UnitY, denominator = new Vector3(0f, 1f, 1f) };

    private static KernelRecord Rational(Tone_curve_rational_parameters curve) => KernelRecord.Of(curve).Called(ShaderFunction.ToneCurveRational);

    private static KernelRecord Rational(Tone_curve_rational_parameters curve, WhiteLevel level, Gamut working, Picture input)
        => KernelRecord.Of(bind => {
            (metal_table_texture statistic, float white) = Leveled(level, working, input, bind);
            return curve with { statistic = statistic, white = white };
        }).Called(ShaderFunction.ToneCurveRational);

    private static (metal_table_texture Statistic, float Value) Leveled(WhiteLevel level, Gamut working, Picture input, Func<KernelSource, metal_table_texture> bind)
        => level switch {
            float stated => (default, stated),
            FrameStatistic statistic => (bind(Statistic(input, statistic, working)), 0f),
        };

    private static Picture.Measured Statistic(Picture input, FrameStatistic statistic, Gamut working) => new(input, new Measurement.Luminance(statistic, working));

    // --- [LIGHTS]

    internal static Picture Lit(SignalLight light)
        => s_lights.GetValue(light, static signal => new Picture.Point(
            PixelKernel.Of(new Signal_color { color = new Vector4(signal.Linear.AsVector3(), 1f) }).Drawn(Statistics.Texel),
            signal.Encoding));

    internal static Picture Table(ReadOnlySpan<Vector4> lights, Transfer signal)
        => Picture.Table(lights).Map(straight => new Picture.Point(straight.Opaque, signal.Encode).WithAlpha(straight)).ThrowIfFail();

    internal static Picture Table(ColorEncoding encoding, params Seq<Unicolour> colors) => Table(colors.Map(encoding.Gamut.Linear).AsSpan(), encoding.Transfer);
}
