using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Benchmarking;

namespace Rasm.Graphics.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record NoisyAovBuffers(int Width, int Height, ImmutableArray<Vector4> Color, ImmutableArray<Vector4> Albedo, ImmutableArray<Vector4> Normal);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PlateFixtures {
    internal static Vector4[] CreateHdrPlate(int width, int height, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        float invW = 1f / float.Max(1, width - 1);
        float invH = 1f / float.Max(1, height - 1);
        return ImmutableCollectionsMarshal.AsArray(new DeterministicLcg(seed).Generate(checked(width * height), (rng, index) => {
            (int x, int y) = (index % width, index / width);
            (float fx, float fy) = (x * invW, y * invH);
            (float jitter, DeterministicLcg next) = rng.NextSingle();
            float specular = x % 37 is 0 && y % 29 is 0 ? 4.5f : 0f;
            return (new Vector4(
                fx * 1.4f + jitter * 0.08f + specular,
                fy * 1.1f + float.Sin((fx + fy) * float.Pi) * 0.35f + jitter * 0.06f,
                (1f - fx) * 0.9f + fy * 0.5f + jitter * 0.05f,
                0.25f + 0.75f * ((x + y) % 8 / 7f)), next);
        }).Items) ?? throw new InvalidOperationException("The generated image has no storage.");
    }

    internal static NoisyAovBuffers CreateNoisyAovSet(int width, int height, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        (ImmutableArray<(Vector4 Color, Vector4 Albedo, Vector4 Normal)> texels, _) = new DeterministicLcg(seed).Generate(checked(width * height), (rng, index) => {
            bool leftHalf = index % width < width / 2;
            (float n1, DeterministicLcg drawn) = rng.NextSingle();
            (float n2, DeterministicLcg next) = drawn.NextSingle();
            float noise = (n1 - n2) * 0.75f;
            Vector3 baseLight = leftHalf ? new Vector3(1.4f, 2.6f, 3.8f) : new Vector3(6.2f, 2.1f, 1.3f);
            return ((
                new Vector4(Vector3.Max(Vector3.Zero, baseLight + new Vector3(noise, -0.5f * noise, 0.7f * noise)), 1f),
                leftHalf ? new Vector4(0.28f, 0.62f, 0.84f, 1f) : new Vector4(0.86f, 0.27f, 0.36f, 1f),
                leftHalf ? new Vector4(0f, 0f, 1f, 1f) : new Vector4(0.6f, 0f, 0.8f, 1f)), next);
        });
        return new NoisyAovBuffers(width, height, [.. texels.Select(static texel => texel.Color)], [.. texels.Select(static texel => texel.Albedo)], [.. texels.Select(static texel => texel.Normal)]);
    }

    internal static ulong HashPixels(string label, ReadOnlySpan<Vector4> pixels) {
        DigestValidator.Require(label, !pixels.IsEmpty && pixels.ContainsAnyExcept(pixels[0]));
        DigestValidator.Require(label, !MemoryMarshal.Cast<Vector4, float>(pixels).ContainsAnyExceptInRange(float.MinValue, float.MaxValue));
        return DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan(pixels));
    }
}
