using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CommandDefinitionTests {
    private sealed record Size(int Width, int Height);

    private sealed record Frame(Size Outer, Size Inner);

    private sealed record Wall(double Height);

    private static readonly Property<Wall, double> s_height = Property.Of(static (Wall wall) => wall.Height) with { Domain = static _ => new Domain<double>.Measured(Scale.Length) };

    [Fact]
    public void AnOptionNamingTwoDerivedLeavesCannotSilentlyChooseOneOfThem() {
        CommandDefinition command = CommandDefinition.Of(nameof(Frame), new Frame(new Size(1, 1), new Size(1, 1)), static (_, _) => unitIO);

        Expect.FailedReason(command.Accepts(MacroStep.Of(nameof(Size.Width).ToUpperInvariant(), 5d)), RhinoReason.Repeated);
    }

    [Fact]
    public void AButtonStatesALengthInMetersSoEveryModelDrawsTheSameWall() {
        CommandDefinition draw = CommandDefinition.Of("DrawWall", new Wall(0d), static (_, _) => unitIO, [s_height]);

        Assert.Equal("! _DrawWall _Height=2.7m", Macro.Of(draw, MacroStep.Of(s_height, 2.7d)).Text.ThrowIfFail());
    }
}
