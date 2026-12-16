extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ConstructedPlugInTests : CSharpAnalyzerVerifier<ConstructedPlugInRule> {
    [Fact]
    public Task ReportsAPlugInConstructedInCode() => VerifyAnalyzerAsync(
        """
        using Rhino.PlugIns;

        internal sealed class Shell : PlugIn;

        internal static class Loads {
            internal static PlugIn Made() => {|#0:new Shell()|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("new Shell()"));

    [Fact]
    public Task KeepsThePlugInRhinoLoaded() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino.PlugIns;

        internal sealed class Shell : PlugIn;

        internal static class Loads {
            internal static PlugIn? Found(Guid id) => PlugIn.Find(id);
        }
        """);
}
