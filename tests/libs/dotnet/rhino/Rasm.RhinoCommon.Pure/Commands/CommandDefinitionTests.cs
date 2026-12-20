using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Rasm.Presentation.Editing.Properties;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CommandDefinitionTests {
    private sealed record Size(int Width, int Height);

    private sealed record Frame(Size Outer, Size Inner);

    [Fact]
    public void AnOptionNamingTwoDerivedLeavesCannotSilentlyChooseOneOfThem() {
        CommandProperties properties = CommandProperties.Of(Option<Frame>.None, Property.Derived<Frame>());
        MacroStep.Assign step = new(nameof(Size.Width).ToUpperInvariant(), new ScriptValue.Number(5));

        Expect.FailedReason(properties.Accepts(step), RhinoReason.Repeated);
    }
}
