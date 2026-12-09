using System.Numerics;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Random;
using Rasm.Imaging.Tone;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public abstract partial record ProceduralField {
    public sealed record ReferenceScene(ReferenceLighting Lighting, int Seed) : ProceduralField {
        public Seq<Highlight> Highlights =>
            new Xoshiro256StarStar(Seed, threadSafe: false) switch {
                var random => Lighting.Highlights + toSeq(Range(0, Lighting.Dapples)).Map(_ => new Highlight(
                    new Vector2((float)ContinuousUniform.Sample(random, -1d, 1d), (float)ContinuousUniform.Sample(random, -1d, 1d)),
                    (float)ContinuousUniform.Sample(random, 8d, 22d), (float)ContinuousUniform.Sample(random, 0.3d, 0.8d), Lighting.Tint)).Strict(),
            };
    }
}
