using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class StaticAppKitStateTests : CSharpAnalyzerVerifier<StaticAppKitStateRule> {
    [Fact]
    public Task ReportsAppKitStateBuiltInAStaticInitializer() => VerifyAnalyzerAsync(
        """
        using AppKit;

        internal static class Palette {
            internal static readonly NSColor Accent = {|#0:NSColor.Red|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Accent", "NSColor.Red"));

    [Fact]
    public Task KeepsAppKitStateDeferredToItsReader() => VerifyAnalyzerAsync(
        """
        using System;
        using AppKit;

        internal static class Palette {
            internal static readonly Lazy<NSColor> Accent = new(() => NSColor.Red);
        }
        """);
}
