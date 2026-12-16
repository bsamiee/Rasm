extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScriptedMemberTests : CSharpAnalyzerVerifier<ScriptedMemberRule> {
    [Fact]
    public Task ReportsAScriptOfACommandAnSdkMemberRuns() => VerifyAnalyzerAsync(
        """
        using Rhino;

        internal static class Automation {
            private const string Undo = "_Undo";

            internal static bool Exported(string path) => RhinoApp.RunScript({|#0:$"_-Export \"{path}\" _Enter"|}, echo: false);

            internal static bool Undone() => RhinoApp.RunScript({|#1:Undo|}, echo: false);

            internal static bool Zoomed(uint document) => RhinoApp.RunScript(document, {|#2:"_Zoom _Extents"|}, echo: false);

            internal static bool Purged(string scope) => RhinoApp.RunScript({|#3:"_-Purge " + scope|}, echo: false);

            internal static void Cleared() => RhinoApp.RunMenuScript({|#4:"!_SelNone"|});

            internal static bool Rendered() => RhinoApp.RunScript({|#5:"_-Render"|}, echo: false);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoApp.RunScript", "Export", "RhinoDoc.ExportSelected` or `RhinoDoc.Export"),
        Diagnostic().WithLocation(1).WithArguments("RhinoApp.RunScript", "Undo", "RhinoDoc.Undo"),
        Diagnostic().WithLocation(2).WithArguments("RhinoApp.RunScript", "Zoom Extents", "RhinoViewport.ZoomExtents"),
        Diagnostic().WithLocation(3).WithArguments("RhinoApp.RunScript", "Purge", "RhinoDoc.Purge"),
        Diagnostic().WithLocation(4).WithArguments("RhinoApp.RunMenuScript", "SelNone", "ObjectTable.UnselectAll"),
        Diagnostic().WithLocation(5).WithArguments("RhinoApp.RunScript", "Render", "RenderPipeline.Render"));

    [Fact]
    public Task KeepsScriptsOfCommandsWithNoMemberAndScriptsBuiltAtRunTime() => VerifyAnalyzerAsync(
        """
        using Rhino;

        internal static class Automation {
            internal static bool Drawn() => RhinoApp.RunScript("_Line 0,0,0 10,0,0", echo: false);

            internal static bool PlugIn() => RhinoApp.RunScript("_-MarkerPlace _Enter", echo: false);

            internal static bool Windowed() => RhinoApp.RunScript("_Zoom _Window", echo: false);

            internal static bool Given(string script) => RhinoApp.RunScript(script, echo: false);
        }
        """);
}
