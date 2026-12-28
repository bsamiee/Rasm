using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Metal.Tests.Pipelines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DistanceFieldTests {
    [Fact]
    public void AFieldThatOutgrowsTheStackOfItsKernelIsRefused() {
        DistanceField leaf = DistanceField.Shape.Box(new(0.25f, 0.25f));
        DistanceField field = Enumerable.Range(0, 80).Aggregate(leaf, (current, _) => new DistanceField.Joined(leaf, current, ShapeOperation.Difference, 0.01f));

        _ = Expect.FailedReason(field.Drawn(new FieldPlacement(UnitPoint.Center, Angle.Zero), PixelExtent.Validated(8, 8).ThrowIfFail()), ImagingReason.Oversize);
    }
}
