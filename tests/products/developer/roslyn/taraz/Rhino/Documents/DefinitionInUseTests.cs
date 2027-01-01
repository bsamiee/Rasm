using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DefinitionInUseTests : RhinoRuleTest<RhinoTemplateRule> {
    [Fact]
    public Task ExistenceTestsPreserveTheSearchLevelAndEvaluateItOnce()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using System;
            using System.Linq;
            using Rhino.DocObjects;

            internal static class Blocks {
                internal static bool Placed(InstanceDefinition block, Func<int> level)
                    => {{edit("{|TRH0203:0 < block.GetReferences(level()).Length|}", "block.InUse(level())")}};

                internal static bool Unused(InstanceDefinition block) => {{edit("{|TRH0203:!block.GetReferences(2).Any()|}", "!block.InUse(2)")}};

                internal static bool Multiple(InstanceDefinition block) => block.GetReferences(2).Length > 1;
            }
            """,
        });
}
