extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlatformTwinTests : CSharpAnalyzerVerifier<PlatformTwinRule> {
    [Fact]
    public Task ReportsAPlainMemberWithAGrasshopperTwin() => VerifyAnalyzerAsync(
        """
        using Eto.Forms;
        using Grasshopper2.Extensions;

        internal static class Keyed {
            internal static bool Copying(Keys keys) => keys.HasFlag({|#0:Keys.Control|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Keys.Control", "KeyboardExtensionMethods.HasCommand", "tests Command on macOS and Control elsewhere"));

    [Fact]
    public Task KeepsTheGrasshopperTwin() => VerifyAnalyzerAsync(
        """
        using Eto.Forms;
        using Grasshopper2.Extensions;

        internal static class Keyed {
            internal static bool Copying(Keys keys) => keys.HasCommand();
        }
        """);
}
