using System.Numerics;
using System.Runtime.CompilerServices;
using MathNet.Numerics.RootFinding;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AcesTables {
    private const int Hues = 360;
    private const float ReferenceLuminance = 100f;
    private const float TonescaleContrast = 1.15f;
    private const float TonescaleFlare = 0.04f;

    private static readonly PixelExtent s_extent = PixelExtent.Validated(Hues + 1, 2).ThrowIfFail();
    private static readonly ConditionalWeakTable<AcesRendering, StrongBox<(Aces_rendering Record, PixelPass Texture)>> s_rendering = [];

    internal static KernelDispatch Encode(ColorTransform.Aces aces) {
        (Aces_rendering record, PixelPass texture) = s_rendering.GetValue(aces.Rendering, static rendering => {
            Aces_rendering coefficients = Coefficients(rendering);
            return new((coefficients, new PixelPass.Kernel(new PixelKernel<Aces_rendering>(coefficients), [], s_extent)));
        }).Value;
        return Parameters.Of(bind => new Aces_parameters {
            tables = bind(texture),
            rendering = record,
            inverted = aces.Inverted.Flag,
        }).Called(aces.Inverted ? "aces_inverse" : "aces_forward");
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
