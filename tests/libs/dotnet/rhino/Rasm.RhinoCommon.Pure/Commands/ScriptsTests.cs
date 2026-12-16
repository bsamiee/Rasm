using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScriptsTests {

    // --- [QUOTING]

    [Fact]
    public void AQuotedArgumentCannotSplitTheCommandOrRestartItsNestedContinuation() {
        Macro next = new("Zoom", [new MacroStep.Literal(new ScriptValue.Named("Extents"))]) { Entry = MacroEntry.Nested };
        Macro macro = new("SaveAs", [
            new MacroStep.Literal(new ScriptValue.Quoted("study 2 ! _Delete.3dm")),
            new MacroStep.Enter(),
        ]) { Scripted = true, Then = Some(next) };

        Assert.EndsWith("\"study 2 ! _Delete.3dm\" _Enter '_Zoom _Extents", macro.Text.ThrowIfFail(), StringComparison.Ordinal);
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
