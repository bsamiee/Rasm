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

    private sealed record Wall(double Thickness = 0.215d, double Height = 0d);

    private const string Unbuilt = "A wall needs a height";

    private static readonly Property<Wall, double> s_height = Property.Of(static (Wall wall) => wall.Height) with { Domain = static _ => new Domain<double>.Measured(Scale.Length) };

    private static readonly CommandDefinition s_draw = CommandDefinition.Of("DrawWall", new Wall(), static (_, _) => unitIO, [s_height],
        ready: static wall => wall.Height > 0d ? unit : Error.New(Unbuilt));

    [Fact]
    public void AnOptionNamingTwoDerivedLeavesCannotSilentlyChooseOneOfThem() {
        CommandDefinition command = CommandDefinition.Of(nameof(Frame), new Frame(new Size(1, 1), new Size(1, 1)), static (_, _) => unitIO);

        Expect.FailedReason(command.Accepts(MacroStep.Of(nameof(Size.Width).ToUpperInvariant(), 5d)), RhinoReason.Repeated);
    }

    [Fact]
    public void AButtonStatesALengthInMetersSoEveryModelDrawsTheSameWall()
        => Assert.Equal("! _DrawWall _Height=2.7m", Macro.Of(s_draw, MacroStep.Of(s_height, 2.7d)).Text.ThrowIfFail());

    [Fact]
    public void AButtonSaysWhatItsCommandWouldRefuse() {
        Assert.Equal([Unbuilt], s_draw.Item().Presentation.Notes);
        Assert.Empty(s_draw.Item(MacroStep.Of(s_height, 2.7d)).Presentation.Notes);
    }
}
