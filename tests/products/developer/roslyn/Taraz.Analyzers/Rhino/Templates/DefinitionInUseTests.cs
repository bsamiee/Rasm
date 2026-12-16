extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DefinitionInUseTests : CSharpCodeFixVerifier<RhinoTemplateRule> {
    [Fact]
    public Task ReportsAReferenceCountTestedAgainstZero() => VerifyCodeFixAsync(
        """
        using Rhino.DocObjects;

        internal static class Blocks {
            internal static bool Placed(InstanceDefinition definition) => {|TRZ2029:definition.GetReferences(0).Length > 0|};

            internal static bool Unplaced(InstanceDefinition definition) => {|TRZ2029:definition.GetReferences(1).Length == 0|};
        }
        """,
        """
        using Rhino.DocObjects;

        internal static class Blocks {
            internal static bool Placed(InstanceDefinition definition) => definition.InUse(0);

            internal static bool Unplaced(InstanceDefinition definition) => !definition.InUse(1);
        }
        """);

    [Fact]
    public Task KeepsAReferenceCountTestedAgainstAnotherBound() => VerifyAnalyzerAsync(
        """
        using Rhino.DocObjects;

        internal static class Blocks {
            internal static bool Repeated(InstanceDefinition definition) => definition.GetReferences(0).Length > 1;
        }
        """);
}
