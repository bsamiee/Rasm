using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Commands;

public sealed class MacroTests {
    public static TheoryData<string> Unquotable => ["", "a\"b", "a\rb", "a\nb", "a\0b"];

    [Theory]
    [MemberData(nameof(Unquotable))]
    public void AnUnquotableArgumentInALaterCommandRejectsTheEntireMacro(string name) {
        Macro save = new("SaveAs", [new MacroStep.Literal(new ScriptValue.Quoted(name)), new MacroStep.Enter()]) { Scripted = true };
        Macro chain = new("SelAll", []) { Then = Some(save) };
        Assert.Equal(name, Expect.FailedReason(chain.Text, RhinoReason.Unqualified).Subject);
    }
}
