using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino.RhinoCommon;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class ScriptedMemberTests : CodeFixVerifier<ScriptedMemberRule, RhinoCodeFix, CSharpCodeFixTest<ScriptedMemberRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyACompleteCommandInTheScriptArgumentHasAnSdkReplacement()
        => VerifyAnalyzerAsync("""
        using Rhino;

        internal static class Automation {
            internal static bool Named(string file)
                => RhinoApp.RunScript(mruDisplayString: "", echo: false, script: {|#0:$"_-Export \"{file}\" _Enter"|});

            internal static bool Draw()
                => RhinoApp.RunScript(mruDisplayString: "_Undo", echo: false, script: "_Redo");

            internal static bool Extension(string suffix) => RhinoApp.RunScript("_Undo" + suffix, false);
            internal static bool View(string mode) => RhinoApp.RunScript($"_Zoom _Extents{mode}", false);
            internal static bool Selected(uint document) => RhinoApp.RunScript(document, {|#1:"_Zoom _Selected"|}, false);
            internal static bool Close() => RhinoApp.RunScript({|#2:"_-CloseRenderWindow"|}, false);
            internal static void Menu() => RhinoApp.RunMenuScript("_-CloseRenderWindow");
            internal static bool Cancel() => RhinoApp.RunScript("!_-CloseRenderWindow", false);
            internal static bool Echo() => RhinoApp.RunScript("_-CloseRenderWindow", true);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoApp.RunScript", "Export", "RhinoDoc.ExportSelected` or `RhinoDoc.Export"),
        Diagnostic().WithLocation(1).WithArguments("RhinoApp.RunScript", "Zoom Selected", "RhinoViewport.ZoomExtentsSelected"),
        Diagnostic().WithLocation(2).WithArguments("RhinoApp.RunScript", "CloseRenderWindow", "RenderPipeline.CloseWindow"));
}
