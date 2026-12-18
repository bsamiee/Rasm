using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Rasm.UI.Editing.Properties;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CommandDefinitionTests {
    private sealed record Size(int Width, int Height);

    [Fact]
    public void AnAmbiguousOptionCannotSilentlyChooseOneOfTwoMatchingProperties() {
        Property<Size, int> width = Property.Of<Size, int>(static size => size.Width);
        CommandProperties properties = CommandProperties.Of(Some(new Size(2, 3)), width, width);
        MacroStep.Assign step = new(nameof(Size.Width).ToUpperInvariant(), new ScriptValue.Number(5));

        Expect.FailedReason(properties.Accepts(step), RhinoReason.Repeated);
    }
}
