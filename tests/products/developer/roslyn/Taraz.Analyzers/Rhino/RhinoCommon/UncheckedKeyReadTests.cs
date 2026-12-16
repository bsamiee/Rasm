extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UncheckedKeyReadTests : CSharpAnalyzerVerifier<UncheckedKeyReadRule> {
    [Fact]
    public Task ReportsAGetterAndAnIndexerWithNoKeyTest() => VerifyAnalyzerAsync(
        """
        using Rhino;
        using Rhino.Collections;

        internal static class Preferences {
            internal static string Unit(PersistentSettings settings) => {|#0:settings.GetString("unit")|};

            internal static object Width(ArchivableDictionary entries) => {|#1:entries["width"]|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("settings.GetString(\"unit\")", "PersistentSettings.TryGetString"),
        Diagnostic().WithLocation(1).WithArguments("entries[\"width\"]", "ArchivableDictionary.TryGetValue"));

    [Fact]
    public Task KeepsADefaultOverloadAndAReadUnderAKeyTest() => VerifyAnalyzerAsync(
        """
        using System.Collections.Generic;
        using System.Linq;
        using Rhino;
        using Rhino.Collections;

        internal static class Preferences {
            internal static string Unit(PersistentSettings settings) => settings.GetString("unit", "mm");

            internal static double Width(ArchivableDictionary entries) => entries.ContainsKey("width") ? entries.GetDouble("width") : 0;

            internal static IEnumerable<object> Values(ArchivableDictionary entries) => entries.Keys.Select(key => entries[key]);
        }
        """);
}
