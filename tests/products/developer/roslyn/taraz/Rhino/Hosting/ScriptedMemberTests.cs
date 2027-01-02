using Taraz.Rhino.Hosting;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScriptedMemberTests : RhinoRuleTest<ScriptedMemberRule> {
    [Fact]
    public Task OnlyACompleteCommandInTheScriptArgumentHasAnSdkReplacement()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Commands;

        [CommandStyle(Style.ScriptRunner)]
        internal sealed class AutomationCommand : Command {
            public override string EnglishName => "Draw";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                RhinoApp.RunScript(echo: false, script: {|#0:"_-Export \"drawing.3dm\" _Enter"|});
                RhinoApp.RunScript(doc.RuntimeSerialNumber, {|#1:"_Zoom _Selected"|}, false);
                RhinoApp.RunScript("_Undo _Enter _Enter", false);
                RhinoApp.RunScript(5, "_Zoom _Selected", false);
                RhinoApp.Idle += (_, _) => RhinoApp.RunScript("_Undo", false);
                return RhinoApp.RunScript("_Undo", false) ? Result.Success : Result.Failure;
            }
        }

        internal static class Automation {
            internal static bool Named(string file)
                => RhinoApp.RunScript(mruDisplayString: "", echo: false, script: $"_-Export \"{file}\" _Enter");

            internal static bool File() => RhinoApp.RunScript(echo: false, script: "_-Export \"drawing.3dm\" _Enter");
            internal static bool Transparent() => RhinoApp.RunScript("'_Zoom _Selected", false);

            internal static bool Draw()
                => RhinoApp.RunScript(mruDisplayString: "_Undo", echo: false, script: "_Redo");

            internal static bool Extension(string suffix) => RhinoApp.RunScript("_Undo" + suffix, false);
            internal static bool View(string mode) => RhinoApp.RunScript($"_Zoom _Extents{mode}", false);
            internal static bool Selected(uint document) => RhinoApp.RunScript(document, "_Zoom _Selected", false);
            internal static bool Close() => RhinoApp.RunScript("_-CloseRenderWindow", false);
            internal static void Menu() => RhinoApp.RunMenuScript("_Undo");
            internal static bool Cancel() => RhinoApp.RunScript("!_Undo", false);
            internal static bool Echo() => RhinoApp.RunScript("_Undo", true);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoApp.RunScript", "Export", "RhinoDoc.ExportSelected` or `RhinoDoc.Export"),
        Diagnostic().WithLocation(1).WithArguments("RhinoApp.RunScript", "Zoom Selected", "RhinoViewport.ZoomExtentsSelected"));
}
