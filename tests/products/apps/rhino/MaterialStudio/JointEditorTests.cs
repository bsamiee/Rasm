using System.Numerics;
using MaterialStudio.Editing;
using Rasm.Materials;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class JointEditorTests {
    private const float Width = 0.01f;

    public static TheoryData<string, material_joint, float, float, float> Named
        => new() {
            { "flush", new material_joint { fullness = 2f }, 0f, 0f, 0f },
            { "concave", new material_joint { recess = 0.001f, hollow = 0.003f, fullness = 2f }, 0.001f, 0.004f, 0.001f },
            { "raked", new material_joint { recess = 0.01f, fullness = 2f }, 0.01f, 0.01f, 0.01f },
            { "weathered", new material_joint { fullness = 2f, splay = 0.005f, shed = 1.5708f }, 0f, 0.0025f, 0.005f },
            { "struck", new material_joint { fullness = 2f, splay = -0.005f, shed = 1.5708f }, 0.005f, 0.0025f, 0f },
            { "beaded", new material_joint { recess = 0.005f, hollow = -0.004f, fullness = 2f }, 0.005f, 0.001f, 0.005f },
        };

    [Theory]
    [MemberData(nameof(Named), DisableDiscoveryEnumeration = true)]
    public void ANamedJointMeetsItsBricksAndItsMiddleAtTheDepthsOfItsSection(string name, material_joint joint, float foot, float middle, float head) {
        Assert.NotEmpty(name);
        Assert.Equal(foot, joint.Depth(-1f), 5);
        Assert.Equal(middle, joint.Depth(0f), 5);
        Assert.Equal(head, joint.Depth(1f), 5);
    }

    [Theory]
    [MemberData(nameof(Named), DisableDiscoveryEnumeration = true)]
    public void DraggingOneEdgeLeavesTheOtherWhereItWas(string name, material_joint joint, float foot, float middle, float head) {
        Assert.NotEmpty(name);
        Grips<material_joint> points = JointEditor.Points(Width);
        Seq<Grip> grips = points.Read(joint);
        material_joint sloped = points.Moved(joint, Seq(grips[2] with { At = new Vector2(-0.007f, Width / 2f) }), KeyModifiers.None).Value;

        Assert.Equal((-foot, -middle, -head), (float.Round(grips[0].At.X, 5), float.Round(grips[1].At.X, 5), float.Round(grips[2].At.X, 5)));
        Assert.Equal(foot, sloped.Depth(-1f), 5);
        Assert.Equal(0.007f, sloped.Depth(1f), 5);
        Assert.Equal(joint.hollow, sloped.hollow);
    }

    [Fact]
    public void SlopingAFlushJointMakesItShedWaterDown() {
        Grips<material_joint> points = JointEditor.Points(Width);
        material_joint flush = new() { fullness = 2f };
        material_joint sloped = points.Moved(flush, Seq(points.Read(flush)[2] with { At = new Vector2(-0.005f, Width / 2f) }), KeyModifiers.None).Value;

        Assert.Equal((0.005f, float.Pi / 2f), (float.Round(sloped.splay, 5), sloped.shed));
    }
}
