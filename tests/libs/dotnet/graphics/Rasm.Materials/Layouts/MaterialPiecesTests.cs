using Rasm.Materials.Layouts;
using Xunit;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Tests.Layouts;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialPiecesTests {
    [Fact]
    public void BlocksOfOneArchShareARingWhicheverHeaderTheyStandIn() {
        LayoutPlace block = new(0, 0, material_leaf_voussoir, 1u);
        LayoutPlace header = block with { Along = 5, Course = 65_536 };

        Assert.True(block.SameRing(header) && header.SameRing(block));
        Assert.All([block with { Course = 4_096 }, block with { Zone = 2u }, block with { Leaf = 0 }, block with { Leaf = material_leaf_line }],
            other => Assert.False(block.SameRing(other) || other.SameRing(block)));
    }
}
