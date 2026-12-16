using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Rasm.UI.Editing.Properties;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

public sealed class MacroTests {
    private sealed record Size(int Width, int Height);

    [Fact]
    public void AnAmbiguousOptionCannotSilentlyChooseOneOfTwoMatchingProperties() {
        Property<Size, int> width = Property.Of<Size, int>(static size => size.Width);
        CommandProperties properties = CommandProperties.Of(Some(new Size(2, 3)), width, width);
        MacroStep.Assign step = new(nameof(Size.Width).ToLowerInvariant(), new ScriptValue.Number(5));

        Expect.FailedReason(properties.Accepts(step), RhinoReason.Repeated);
    }

    [Fact]
    public void AQuotedArgumentCannotSplitTheCommandOrRestartItsNestedContinuation() {
        Macro next = new("Zoom", [new MacroStep.Literal(new ScriptValue.Named("Extents"))]) { Entry = MacroEntry.Nested };
        Macro macro = new("SaveAs", [
            new MacroStep.Assign("SaveTextures", ScriptValue.Off),
            new MacroStep.Literal(new ScriptValue.Quoted("study 2 ! _Delete.3dm")),
            new MacroStep.Enter(),
        ]) { Scripted = true, Then = Some(next) };

        Assert.Equal("""! _-SaveAs _SaveTextures=_No "study 2 ! _Delete.3dm" _Enter '_Zoom _Extents""", macro.Text.ThrowIfFail());
    }

    public static TheoryData<string> Unquotable => ["", "a\"b", "a\rb", "a\nb", "a\0b"];

    [Theory]
    [MemberData(nameof(Unquotable))]
    public void AnUnquotableArgumentInALaterCommandRejectsTheEntireMacro(string name) {
        Macro save = new("SaveAs", [new MacroStep.Literal(new ScriptValue.Quoted(name)), new MacroStep.Enter()]) { Scripted = true };
        Macro chain = new("SelAll", []) { Then = Some(save) };
        Assert.Equal(name, Expect.FailedReason(chain.Text, RhinoReason.Unqualified).Subject);
    }
}
