using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlatformNameSetTests : CSharpAnalyzerVerifier<PlatformMemberAnalyzer> {
    [Fact]
    public Task ReportsTheRunningPlatformsInvalidCharSetsAndIgnoresOtherPathMembersAndSameNamedSetsElsewhere() => VerifyAnalyzerAsync(
        """
        using System;
        using System.IO;

        internal static class Sets {
            internal static char[] FileNames => {|#0:Path.GetInvalidFileNameChars()|};
            internal static Func<char[]> Paths => {|#1:Path.GetInvalidPathChars|};
            internal static string Leaf(string path) => Path.GetFileName(path);
            internal static char[] Local => Names.Path.GetInvalidFileNameChars();
        }

        namespace Names {
            internal static class Path {
                internal static char[] GetInvalidFileNameChars() => [];
            }
        }
        """,
        Diagnostic("RASM3111").WithLocation(0).WithArguments("Path.GetInvalidFileNameChars()"),
        Diagnostic("RASM3111").WithLocation(1).WithArguments("Path.GetInvalidPathChars"));
}
