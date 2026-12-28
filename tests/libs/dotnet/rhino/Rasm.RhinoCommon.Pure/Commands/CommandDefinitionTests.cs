using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CommandDefinitionTests {
    private sealed record Size(int Width, int Height);

    private sealed record Frame(Size Outer, Size Inner);

    [Fact]
    public void AnOptionNamingTwoDerivedLeavesCannotSilentlyChooseOneOfThem() {
        CommandDefinition command = new(nameof(Frame), static _ => unitIO, CommandProperties.Of(Option<Frame>.None, Property.Derived<Frame>()));

        Expect.FailedReason(command.Accepts(new MacroStep(nameof(Size.Width).ToUpperInvariant(), 5d)), RhinoReason.Repeated);
    }
}
