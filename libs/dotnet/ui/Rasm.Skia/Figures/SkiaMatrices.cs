using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using SkiaSharp;

namespace Rasm.Skia.Figures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SkiaMatrices {
    internal static SKMatrix ScaleTranslation(float scaleX, float scaleY, float transX, float transY)
        => new(scaleX, 0f, transX, 0f, scaleY, transY, 0f, 0f, 1f);

    extension(SKMatrix matrix) {
        internal bool Finite => TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<SKMatrix, float>(new ReadOnlySpan<SKMatrix>(in matrix)));

        internal Option<SKMatrix> Inverse => matrix.TryInvert(out SKMatrix inverted) ? Some(inverted) : None;

        internal SKMatrix Normalized
            => matrix.Persp2 is 1f ? matrix : new(
                matrix.ScaleX / matrix.Persp2, matrix.SkewX / matrix.Persp2, matrix.TransX / matrix.Persp2,
                matrix.SkewY / matrix.Persp2, matrix.ScaleY / matrix.Persp2, matrix.TransY / matrix.Persp2,
                matrix.Persp0 / matrix.Persp2, matrix.Persp1 / matrix.Persp2, 1f);

        internal SKMatrix Canonical
            => new(
                Samples.Canonical(matrix.ScaleX), Samples.Canonical(matrix.SkewX), Samples.Canonical(matrix.TransX),
                Samples.Canonical(matrix.SkewY), Samples.Canonical(matrix.ScaleY), Samples.Canonical(matrix.TransY),
                Samples.Canonical(matrix.Persp0), Samples.Canonical(matrix.Persp1), Samples.Canonical(matrix.Persp2));
    }
}
