using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PointCells(ShortSideLength Spacing, float Density, float Size, float Variation, float Spread, float Softness) {
    public const float Randomness = 0.5f;
    public const float Largest = (1f - Randomness) / 2f;

    public bool IsEmpty => Size is 0f || Density is 0f;

    public double Reach => (double)(float)Spacing * Size * Largest;
}

public sealed record FilmMark(float Likelihood, float White, HashSeed Seed);

public sealed record SpotMarks(FilmMark Mark, PointCells Cells);
