using Microsoft.CodeAnalysis.Testing;
using Riok.Mapperly;
using Taraz.CSharp.Mapperly;
using Xunit;

namespace Taraz.Tests.CSharp.Mapperly.MappingDeclaration;

public sealed class MemberPathMappingTests : CodeFixVerifier<MemberPathMappingRule, CSharpCodeFix, CSharpCodeFixTest<MemberPathMappingRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyTheSelectedUnmodifiedProjectionCanBecomeAMemberPath()
        => new CSharpCodeFixTest<MemberPathMappingRule, CSharpCodeFix> {
            Generators = [typeof(MapperGenerator)],
            TestCode =
                """
            using Riok.Mapperly.Abstractions;

            internal sealed record Name(string Value);
            internal sealed record Entry(Name Label);
            internal sealed record Row(string Text);
            internal sealed record Caption(string Text);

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

                [MapPropertyFromSource(nameof(Caption.Text), Use = nameof(Trimmed))]
                internal static partial Caption Clean(Entry source);

                private static string Trimmed(Entry source) => source.Label.Value.Trim();
            }
            """,
            FixedCode =
                """
            using Riok.Mapperly.Abstractions;

            internal sealed record Name(string Value);
            internal sealed record Entry(Name Label);
            internal sealed record Row(string Text);
            internal sealed record Caption(string Text);

            [Mapper(AutoUserMappings = false, RequiredMappingStrategy = RequiredMappingStrategy.Target)]
            internal static partial class Listing {
                [MapProperty(nameof(@Entry.Label.Value), nameof(Row.Text))]
                internal static partial Row Map(Entry source);

                internal static string Read(Entry source) => source.Label.Value;

                [MapPropertyFromSource(nameof(Caption.Text), Use = nameof(Trimmed))]
                internal static partial Caption Clean(Entry source);

                private static string Trimmed(Entry source) => source.Label.Value.Trim();
            }
            """,
            ExpectedDiagnostics = {
                Diagnostic("TRZ1301").WithLocation(0).WithArguments("Label.Value"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task KeepsDifferentNullAndConversionPolicies()
        => new CSharpCodeFixTest<MemberPathMappingRule, CSharpCodeFix> {
            Generators = [typeof(MapperGenerator)],
            TestCode =
                """
            using Riok.Mapperly.Abstractions;

            internal sealed record OptionalName(string Value);
            internal sealed record Entry(OptionalName? Optional, OptionalName Required);
            internal sealed record Row(string Text);

            [Mapper(AutoUserMappings = false, RequiredMappingStrategy = RequiredMappingStrategy.Target)]
            internal static partial class Listing {
                [MapPropertyFromSource(nameof(Row.Text), Use = nameof(AssumePresent))]
                internal static partial Row FromOptional(Entry source);

                [MapProperty(nameof(Entry.Required), nameof(Row.Text), Use = nameof(ToText))]
                internal static partial Row FromRequired(Entry source);

                private static string AssumePresent(Entry source) => source.Optional!.Value;

                private static string ToText(OptionalName name) => name.Value;
            }

            [Mapper(AutoUserMappings = false, RequiredMappingStrategy = RequiredMappingStrategy.Target)]
            internal static partial class IgnoredBranch {
                [MapperIgnoreSource(nameof(Entry.Required), Justification = "Only the explicit conversion may read this branch.")]
                [MapPropertyFromSource(nameof(Row.Text), Use = nameof(Extract))]
                internal static partial Row Project(Entry source);

                private static string Extract(Entry source) => source.Required.Value;
            }

            [Mapper(AutoUserMappings = false, RequiredMappingStrategy = RequiredMappingStrategy.Target)]
            internal static partial class LiteralText {
                [MapPropertyFromSource(nameof(Row.Text), Use = nameof(PreserveText))]
                internal static partial Row Map(Entry source);

                private static string PreserveText(Entry source) => source.Required.Value;

                [UserMapping(Default = true)]
                private static string Normalize(string text) => text.ToUpperInvariant();
            }
            """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
