using System.Reflection;
using Microsoft.CodeAnalysis.Diagnostics;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Rhino;
using Xunit;

namespace Taraz.Analyzers.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RegistrationTests {
    [Fact]
    public void RuleIdsAreUniqueAcrossInstalledAnalyzers() {
        Assembly[] families = [typeof(TemplateRule).Assembly, typeof(RhinoTemplateRule).Assembly];
        string[] ids = [
            .. from family in families
               from type in family.ExportedTypes
               where type.IsDefined(typeof(DiagnosticAnalyzerAttribute))
               from rule in ((DiagnosticAnalyzer)Activator.CreateInstance(type)!).SupportedDiagnostics
               select rule.Id,
        ];

        Assert.NotEmpty(ids);
        Assert.Distinct(ids, StringComparer.Ordinal);
    }
}
