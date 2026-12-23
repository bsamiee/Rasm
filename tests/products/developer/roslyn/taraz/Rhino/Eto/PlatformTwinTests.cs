using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Eto;
using Xunit;

namespace Taraz.Tests.Rhino.Eto;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PlatformTwinTests : CodeFixVerifier<PlatformMemberRule, RhinoCodeFix, CSharpCodeFixTest<PlatformMemberRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyGrasshopperFontsMeasureInLogicalPixels()
        => VerifyAnalyzerAsync("""
        using Eto.Drawing;
        using Grasshopper2.Eto.Drawing;

        internal static class Labels {
            internal static float CanvasHeight() {
                Font font = StandardFonts.Sans();
                return {|TRH0503:font.LineHeight|};
            }

            internal static float ControlHeight() => SystemFonts.Label().LineHeight;
        }
        """);

    [Fact]
    public Task PlatformShortcutsAndPhysicalControlKeysHaveDifferentMeanings()
        => VerifyAnalyzerAsync("""
        using Eto.Forms;
        using Grasshopper2.Extensions;
        using Rhino.Runtime;

        internal static class Shortcuts {
            internal static bool Includes(Keys keys)
                => {|TRH0503:keys.HasFlag(HostUtils.RunningOnOSX ? Keys.Application : Keys.Control)|};

            internal static bool Exact(Keys keys)
                => {|TRH0503:keys == (!HostUtils.RunningOnOSX ? Keys.Control : Keys.Application)|};

            internal static bool EtoIncludes(Keys keys)
                => {|TRH0503:keys.HasFlag(Eto.Platform.Instance.IsMac ? Keys.Application : Keys.Control)|};

            internal static bool Physical(Keys keys) => keys.HasFlag(Keys.Control);
            internal static bool AnyCommand(Keys keys) => keys.HasCommand();
            internal static bool CommandAlone(Keys keys) => keys.IsControl();
        }
        """);

    [Fact]
    public Task GrasshopperSolveUsesTheHostRedrawOperation()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Extensions;
        using Grasshopper2.UI;
        using Rhino;

        internal sealed class Preview(RhinoDoc document) : Component(Nomen.Empty) {
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess data) {
                {|TRH0503:document.Views.Redraw()|};
                document.RedrawAndReturnImmediately();
            }

            internal void PanelChanged() => document.Views.Redraw();
        }
        """);
}
