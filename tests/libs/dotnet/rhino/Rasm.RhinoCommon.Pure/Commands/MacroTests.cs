using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MacroTests {
    [Fact]
    public void AQuotedArgumentCannotSplitTheCommandOrRestartItsNestedContinuation() {
        Macro next = new("Zoom", [ScriptWord.Create("Extents")]) { Entry = MacroEntry.Nested };
        Macro macro = new("SaveAs", ["study 2 ! _Delete.3dm", ScriptWord.Enter]) { Scripted = true, Then = Some(next) };

        Assert.Equal("! _-SaveAs \"study 2 ! _Delete.3dm\" _Enter '_Zoom _Extents", macro.Text.ThrowIfFail());
    }

    public static TheoryData<string> Unquotable => ["", "a\"b", "a\rb", "a\nb", "a\0b"];

    [Theory]
    [MemberData(nameof(Unquotable))]
    public void AnUnquotableArgumentInALaterCommandRejectsTheEntireMacro(string name) {
        Macro save = new("SaveAs", [name, ScriptWord.Enter]) { Scripted = true };
        Macro chain = new("SelAll", []) { Then = Some(save) };
        Assert.Equal(name, Expect.FailedReason(chain.Text, RhinoReason.Unqualified).Subject);
    }
}
