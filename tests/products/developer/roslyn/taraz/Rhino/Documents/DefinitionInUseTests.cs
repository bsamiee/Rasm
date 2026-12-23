using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DefinitionInUseTests : CodeFixVerifier<RhinoTemplateRule, RhinoCodeFix, CSharpCodeFixTest<RhinoTemplateRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ExistenceTestsPreserveTheSearchLevelAndEvaluateItOnce()
        => VerifyCodeFixAsync("""
        using System;
        using System.Linq;
        using Rhino.DocObjects;

        internal static class Blocks {
            internal static bool Placed(InstanceDefinition block, Func<int> level)
                => {|TRH0203:0 < block.GetReferences(level()).Length|};

            internal static bool Unused(InstanceDefinition block) => {|TRH0203:!block.GetReferences(2).Any()|};

            internal static bool Multiple(InstanceDefinition block) => block.GetReferences(2).Length > 1;
        }
        """,
        """
        using System;
        using System.Linq;
        using Rhino.DocObjects;

        internal static class Blocks {
            internal static bool Placed(InstanceDefinition block, Func<int> level)
                => block.InUse(level());

            internal static bool Unused(InstanceDefinition block) => !block.InUse(2);

            internal static bool Multiple(InstanceDefinition block) => block.GetReferences(2).Length > 1;
        }
        """);
}
