using Riok.Mapperly;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Mapperly;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MemberPathMappingTests : CSharpAnalyzerVerifier<MemberPathMappingAnalyzer> {
    [Fact]
    public Task ReportsOnlyTheProjectionUsedForAGeneratedMember() => VerifyAsync(new() {
        Generators = [typeof(MapperGenerator)],
        TestCode =
            """
            using Riok.Mapperly.Abstractions;

            internal sealed record Name(string Value);
            internal sealed record Entry(Name Label);
            internal sealed record Row(string Text);

            [Mapper(AutoUserMappings = false, RequiredMappingStrategy = RequiredMappingStrategy.Target)]
            internal static partial class Listing {
                [MapPropertyFromSource(nameof(Row.Text), Use = "label")]
                internal static partial Row Map(Entry source);

                [NamedMapping("label")]
                private static string Project(Entry source) {
                    Name label = source.Label;
                    return {|#0:label.Value|};
                }

                internal static string Read(Entry source) => source.Label.Value;
            }
            """,
    }, [Diagnostic().WithLocation(0).WithArguments("label.Value")]);
}
