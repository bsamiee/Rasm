using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LoadProtectionBesideOutTests : CSharpAnalyzerVerifier<LoadProtectionBesideOutAnalyzer> {
    [Fact]
    public Task ChecksTheOutValueWrittenByTheSameInvocation() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino.PlugIns;

        internal static class Registry {
            internal static (bool Found, bool LoadSilently) Inspect(Guid id, bool? policy) {
                bool found = {|#0:PlugIn.GetLoadProtection(id, out bool silent)|};
                return (found, policy ?? silent);
            }

            internal static (bool Found, bool LoadSilently) Replace(Guid id, bool policy) {
                bool found = PlugIn.GetLoadProtection(id, out bool silent);
                silent = policy;
                return (found, silent);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("GetLoadProtection", "silent"));
}
