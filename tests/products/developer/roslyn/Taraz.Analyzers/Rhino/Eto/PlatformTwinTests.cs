using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Rhino.Eto;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Eto;

public sealed class PlatformTwinTests : CodeFixVerifier<PlatformTwinRule, RhinoCodeFix, CSharpCodeFixTest<PlatformTwinRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ResolutionChangesMutateTheBorrowedFontButMeasurementDoesNot()
        => VerifyAnalyzerAsync("""
        using Eto.Drawing;
        using Grasshopper2.Eto.Drawing;

        internal static class Labels {
            internal static SizeF Measure(Graphics canvas, string text) {
                Font shared = SystemFonts.Label();
                Font alias = shared;
                using Font owned = OsFonts.Label();
                owned.Style = "rhino-resolution-independent-text";
                {|TRZ2203:alias|}.Style = "rhino-resolution-independent-text";
                return canvas.MeasureString(shared, text);
            }

            internal static float CanvasHeight() {
                Font font = StandardFonts.Sans();
                return {|TRZ2203:font.LineHeight|};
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
                => {|TRZ2203:keys.HasFlag(HostUtils.RunningOnOSX ? Keys.Application : Keys.Control)|};

            internal static bool Exact(Keys keys)
                => {|TRZ2203:keys == (!HostUtils.RunningOnOSX ? Keys.Control : Keys.Application)|};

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

            protected override void Process(IDataAccess data) => {|TRZ2203:document.Views.Redraw()|};

            internal void PanelChanged() => document.Views.Redraw();
        }

        internal sealed class Queued(RhinoDoc document) : Component(Nomen.Empty) {
            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess data) => document.RedrawAndReturnImmediately();
        }
        """);
}
