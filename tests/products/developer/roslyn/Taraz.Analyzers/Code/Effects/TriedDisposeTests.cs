using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TriedDisposeTests : CSharpAnalyzerVerifier<TriedDisposeRule> {
    [Fact]
    public Task ReportsAReleaseRunThroughTryAndKeepsOtherTriedActions() => VerifyAnalyzerAsync(
        """
        using System;
        using System.IO;
        using LanguageExt;

        internal static class Released {
            internal static Fin<Unit> Disposed(IDisposable resource) => {|#0:Try.lift(resource.Dispose).Run()|};
            internal static Fin<Unit> Deleted(string path) => Try.lift(() => File.Delete(path)).Run();
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Try.lift(resource.Dispose).Run()", "resource"));
}
