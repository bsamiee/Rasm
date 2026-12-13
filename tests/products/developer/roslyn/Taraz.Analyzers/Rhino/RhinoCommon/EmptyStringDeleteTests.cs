using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EmptyStringDeleteTests : CSharpAnalyzerVerifier<EmptyStringDeleteAnalyzer> {
    [Fact]
    public Task RejectsAStoredEmptyValueAcrossALocalBinding() => VerifyAnalyzerAsync(
        """
        using Rhino.DocObjects.Tables;
        using Rhino.FileIO;

        internal static class Metadata {
            internal static void Live(StringTable table, string section, string entry) {
                string absent = string.Empty;
                {|#0:table.SetString(entry: entry, value: absent, section: section)|};
            }

            internal static void File(File3dmStringTable table, string entry, string current) {
                string value = string.Empty;
                value = current;
                if (value.Length == 0) table.Delete(entry);
                else table.SetString(entry, value);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("table", "absent"));
}
