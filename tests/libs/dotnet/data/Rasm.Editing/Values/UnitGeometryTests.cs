using System.Numerics;
using CsCheck;
using Rasm.Editing.Values;
using Rasm.Testing;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnitGeometryTests {
    [Fact]
    public void AFrameOfAProportionIsTheLargestThatFitsThePictureAndStandsInItsMiddle()
        => Gen.Int[1, 8192].Select(Gen.Int[1, 8192], Gen.Int[1, 8], Gen.Int[1, 8]).Sample(static (width, height, wide, tall) => {
            Vector2 pixels = new(width, height);
            UnitRect frame = UnitRect.Fitted(Factor.Clamped((float)wide / tall), pixels);

            Expect.Close(Largest(pixels, wide, tall) / pixels, frame.High.Vector - frame.Low.Vector, 1e-6);
            Expect.Close(Vector2.One, frame.Low.Vector + frame.High.Vector, 1e-6);
        });

    [Fact]
    public void ACornerDraggedAtAProportionTakesTheLargestFrameInTheDraggedBoxAndKeepsTheCornerAcross()
        => Gen.Int[512, 4096].Select(Gen.Int[512, 4096], Gen.Int[1, 8], Gen.Int[1, 8], Gen.Float[0.1f, 1f], Gen.Float[0.1f, 1f], Gen.Int[0, 3])
            .Sample(static (width, height, wide, tall, across, down, corner) => {
                UnitRect prior = new(UnitPoint.Clamped(new Vector2(0.125f, 0.25f)), UnitPoint.Clamped(new Vector2(0.875f, 0.75f)));
                Vector2 pixels = new(width, height);
                Vector2 side = new(corner & 1, corner >> 1);
                UnitPoint kept = prior.At(UnitPoint.Clamped(side));
                Vector2 box = new Vector2(0.75f, 0.5f) * new Vector2(across, down);

                UnitRect resized = prior.Resized(kept, UnitPoint.Clamped(kept.Vector + (Vector2.One - 2f * side) * box), pixels, Some(Factor.Clamped((float)wide / tall)));

                Assert.Equal(kept, resized.At(UnitPoint.Clamped(side)));
                Expect.Close(Largest(box * pixels, wide, tall) / pixels, resized.High.Vector - resized.Low.Vector, 1e-5);
            });

    [Fact]
    public void AFreeCornerFollowsThePointerAndADragThatLeavesLessThanAPixelChangesNothing() {
        static UnitPoint At(float x, float y) => UnitPoint.Clamped(new Vector2(x, y) / 1024f);
        static UnitRect Dragged(UnitPoint pointer, Option<Factor> proportion = default) => UnitRect.Unit.Resized(UnitPoint.Start, pointer, new Vector2(1024f), proportion);

        Assert.Equal(new UnitRect(UnitPoint.Start, At(512f, 768f)), Dragged(At(512f, 768f)));
        Assert.Equal(new UnitRect(UnitPoint.Start, At(1f, 1f)), Dragged(At(1f, 1f), Some(Factor.Unit)));
        Assert.All(Seq(Dragged(At(0.5f, 512f)), Dragged(At(512f, 0.5f)), Dragged(At(2f, 2f), Some(Factor.Clamped(8f)))), static kept => Assert.Equal(UnitRect.Unit, kept));
    }

    private static Vector2 Largest(Vector2 box, int wide, int tall) => Vector2.Min(box, new Vector2(box.Y * wide / tall, box.X * tall / wide));
}
