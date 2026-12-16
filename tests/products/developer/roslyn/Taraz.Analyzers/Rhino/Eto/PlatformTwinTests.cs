extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Eto;

public sealed class PlatformTwinTests : CSharpAnalyzerVerifier<PlatformTwinRule> {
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
}
