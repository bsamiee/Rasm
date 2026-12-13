using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text;
using Microsoft.IO;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextCorpus {
    Latin = 0,
    PersoArabic = 1,
    MixedBidi = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NoisyAovBuffers(int Width, int Height, ImmutableArray<Vector4> Color, ImmutableArray<Vector4> Albedo, ImmutableArray<Vector4> Normal);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ProceduralFixtures {

    // --- [CONSTANTS]

    public const uint DefaultSeed = 42u;

    public static RecyclableMemoryStreamManager Streams { get; } = new();

    public static T Required<T>(T? value, [CallerArgumentExpression(nameof(value))] string name = "") where T : class =>
        value ?? throw new InvalidOperationException($"Benchmark fixture {name} has not been initialized.");

    private static readonly string[] s_latinWords = [
        "architecture", "elevation", "cantilever", "colonnade", "truss", "masonry", "pavilion", "fenestration",
        "section", "cladding", "daylight", "acoustic", "timber", "vault", "plan", "isometric",
    ];

    private static readonly string[] s_persoArabicWords = [
        "معماری", "قوس", "طاق\u200Cبندی", "رواق", "گنبد", "مقرنس", "کاشی\u200Cکاری", "نورگیر",
        "ایوان", "حیاط", "ستون", "پلان", "برش", "نما", "طراحی", "هندسه",
    ];

    // --- [STREAMS]

    extension(RecyclableMemoryStream stream) {
        public long Rewritten(Func<Stream, IO<Unit>> write) {
            stream.SetLength(0L);
            write(stream).Run();
            return stream.Length;
        }
    }

    // --- [IMAGES]

    public static Vector4[] CreateHdrPlate(int width, int height, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        float invW = 1f / float.Max(1, width - 1);
        float invH = 1f / float.Max(1, height - 1);
        return [.. new DeterministicLcg(seed).Generate(width * height, (rng, index) => {
            (int x, int y) = (index % width, index / width);
            (float fx, float fy) = (x * invW, y * invH);
            (float jitter, DeterministicLcg next) = rng.NextSingle();
            float specular = (x % 37 is 0 && y % 29 is 0) ? 4.5f : 0f;
            return (new Vector4(
                (fx * 1.4f) + (jitter * 0.08f) + specular,
                (fy * 1.1f) + (float.Sin((fx + fy) * float.Pi) * 0.35f) + (jitter * 0.06f),
                ((1f - fx) * 0.9f) + (fy * 0.5f) + (jitter * 0.05f),
                0.25f + (0.75f * ((x + y) % 8 / 7f))), next);
        }).Items];
    }

    public static NoisyAovBuffers CreateNoisyAovSet(int width, int height, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        (ImmutableArray<(Vector4 Color, Vector4 Albedo, Vector4 Normal)> texels, _) = new DeterministicLcg(seed).Generate(width * height, (rng, index) => {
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

    // --- [LUTS]

    public static byte[] CreateCubeLutBytes(int edge) {
        ArgumentOutOfRangeException.ThrowIfLessThan(edge, 2);
        StringBuilder builder = new(edge * edge * edge * 30);
        _ = builder.Append(CultureInfo.InvariantCulture, $"TITLE \"RasmBenchmark_{edge}\"\nLUT_3D_SIZE {edge}\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n");
        float scale = 1f / (edge - 1);
        IEnumerable<string> rows = from b in Enumerable.Range(0, edge)
                                   let fb = b * scale
                                   from g in Enumerable.Range(0, edge)
                                   let fg = g * scale
                                   from r in Enumerable.Range(0, edge)
                                   let fr = r * scale
                                   let outR = float.Clamp((fr * 0.92f) + (fg * 0.06f) + (fb * 0.02f), 0f, 1f)
                                   let outG = float.Clamp((fr * 0.03f) + (fg * 0.94f) + (fb * 0.03f), 0f, 1f)
                                   let outB = float.Clamp((fr * 0.02f) + (fg * 0.05f) + (fb * 0.93f), 0f, 1f)
                                   select string.Create(CultureInfo.InvariantCulture, $"{outR:F6} {outG:F6} {outB:F6}\n");
        _ = builder.AppendJoin("", rows);
        return Encoding.UTF8.GetBytes(builder.ToString());
    }

    // --- [TEXT]

    public static string CreateTextCorpus(int targetCharacters, TextCorpus corpus, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(targetCharacters);
        return string.Concat(LanguageExt.List.unfold((new DeterministicLcg(seed), 0, targetCharacters), (rng, wordCount, remaining) => {
            string[] vocabulary = corpus switch {
                TextCorpus.Latin => s_latinWords,
                TextCorpus.PersoArabic => s_persoArabicWords,
                TextCorpus.MixedBidi => wordCount % 3 is 1 ? s_persoArabicWords : s_latinWords,
            };
            (int index, DeterministicLcg next) = rng.NextInt(0, vocabulary.Length);
            string word = (wordCount is 0 ? "" : wordCount % 12 is 0 ? ". " : " ") + vocabulary[index];
            return remaining is > 0 ? Some((word, next, wordCount + 1, remaining - word.Length)) : Option<(string, DeterministicLcg, int, int)>.None;
        }));
    }
}
