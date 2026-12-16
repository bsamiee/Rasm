extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EmptyStringDeleteTests : CSharpCodeFixVerifier<EmptyStringDeleteRule> {
    [Fact]
    public Task DeletesAnEntryWrittenEmptyThroughALocal() => VerifyCodeFixAsync(
        """
        using Rhino.DocObjects.Tables;

        internal static class Metadata {
            internal static void Clear(StringTable table, string section, string entry) {
                string absent = string.Empty;
                {|TRZ2016:table.SetString(section, entry, absent)|};
            }
        }
        """,
        """
        using Rhino.DocObjects.Tables;

        internal static class Metadata {
            internal static void Clear(StringTable table, string section, string entry) {
                string absent = string.Empty;
                table.Delete(section, entry);
            }
        }
        """);

    [Fact]
    public Task DeletesAnEntryWrittenEmptyThroughNamedArgumentsInWrittenOrder() => VerifyCodeFixAsync(
        """
        using Rhino.DocObjects.Tables;

        internal static class Metadata {
            internal static void Clear(StringTable table, string section, string entry) => {|TRZ2016:table.SetString(entry: entry, value: "", section: section)|};
        }
        """,
        """
        using Rhino.DocObjects.Tables;

        internal static class Metadata {
            internal static void Clear(StringTable table, string section, string entry) => table.Delete(entry: entry, section: section);
        }
        """);

    [Fact]
    public Task ReportsAWriteWhoseResultIsReadWithoutAFix() => VerifyUnfixedAsync(
        """
        using Rhino.FileIO;

        internal static class Metadata {
            internal static string Swap(File3dmStringTable table, string key) => {|#0:table.SetString(key, "")|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("table", "\"\""));

    [Fact]
    public Task KeepsAValueThatIsEmptyByData() => VerifyAnalyzerAsync(
        """
        using Rhino.FileIO;

        internal static class Metadata {
            internal static void Store(File3dmStringTable table, string entry, string current) {
                string value = string.Empty;
                value = current;
                if (value.Length == 0) table.Delete(entry);
                else table.SetString(entry, value);
            }
        }
        """);
}
