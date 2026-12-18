using Microsoft.CodeAnalysis.Testing;
using Riok.Mapperly;
using Riok.Mapperly.Abstractions;
using Taraz.CSharp.Mapperly;
using Xunit;

namespace Taraz.Tests.CSharp.Mapperly;

public sealed class RedundantMemberMappingTests : CodeFixVerifier<RedundantMemberMappingRule, CSharpCodeFix, CSharpCodeFixTest<RedundantMemberMappingRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FixAllRemovesOnlyInferredMappingsBesideAnExplicitConversionAndARename()
        => new CSharpCodeFixTest<RedundantMemberMappingRule, CSharpCodeFix> {
            Generators = [typeof(MapperGenerator)],
            NumberOfFixAllIterations = 1,
            TestCode =
                """
            using Riok.Mapperly.Abstractions;

            internal sealed record Category(int Id, string Name, string ThreadHash, int ParentId);
            internal struct CategoryRow {
                public int Id;
                public string Name;
                public string ThreadHash;
                public int Parent;
            }

            [Mapper]
            internal static partial class Categories {
                [{|TRZ1303:MapProperty(nameof(Category.Id), nameof(CategoryRow.Id))|}]
                [{|TRZ1303:MapProperty(target: nameof(CategoryRow.Name), source: nameof(Category.Name))|}]
                [MapProperty(nameof(Category.ThreadHash), nameof(CategoryRow.ThreadHash), Use = nameof(Normalize))]
                [MapProperty(nameof(Category.ParentId), nameof(CategoryRow.Parent))]
                internal static partial CategoryRow Map(Category source);

                [UserMapping(Default = false)]
                private static string Normalize(string hash) => hash.ToLowerInvariant();
            }
            """,
            FixedCode =
                """
            using Riok.Mapperly.Abstractions;

            internal sealed record Category(int Id, string Name, string ThreadHash, int ParentId);
            internal struct CategoryRow {
                public int Id;
                public string Name;
                public string ThreadHash;
                public int Parent;
            }

            [Mapper]
            internal static partial class Categories {
                [MapProperty(nameof(Category.ThreadHash), nameof(CategoryRow.ThreadHash), Use = nameof(Normalize))]
                [MapProperty(nameof(Category.ParentId), nameof(CategoryRow.Parent))]
                internal static partial CategoryRow Map(Category source);

                [UserMapping(Default = false)]
                private static string Normalize(string hash) => hash.ToLowerInvariant();
            }
            """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task UsesTheEffectiveNamingStrategy()
        => new CSharpCodeFixTest<RedundantMemberMappingRule, CSharpCodeFix> {
            Generators = [typeof(MapperGenerator)],
            TestCode =
                """
            using Riok.Mapperly.Abstractions;

            [assembly: MapperDefaults(PropertyNameMappingStrategy = PropertyNameMappingStrategy.CaseInsensitive)]

            internal sealed record Counter(int Value);
            internal struct CounterRow { public int value; }

            [Mapper]
            internal static partial class UsesAssemblyStrategy {
                [{|TRZ1303:MapProperty(nameof(Counter.Value), nameof(CounterRow.value))|}]
                internal static partial CounterRow Map(Counter source);
            }

            [Mapper(PropertyNameMappingStrategy = PropertyNameMappingStrategy.CaseSensitive)]
            internal static partial class RequiresExplicitMap {
                [MapProperty(nameof(Counter.Value), nameof(CounterRow.value))]
                internal static partial CounterRow Map(Counter source);
            }
            """,
        }.RunAsync(TestContext.Current.CancellationToken);

    public static TheoryData<PropertyNameMappingStrategy, string, string, string> Strategies
        => new() {
            { PropertyNameMappingStrategy.SnakeCase, "print_exposure", "print", "exposure" },
            { PropertyNameMappingStrategy.UpperSnakeCase, "PRINT_EXPOSURE", "PRINT", "EXPOSURE" },
        };

    [Theory]
    [MemberData(nameof(Strategies))]
    public Task PreservesAPreferredNestedSnakeCaseSource(PropertyNameMappingStrategy strategy, string field, string container, string member)
        => new CSharpCodeFixTest<RedundantMemberMappingRule, CSharpCodeFix> {
            Generators = [typeof(MapperGenerator)],
            TestCode =
            $$"""
            using Riok.Mapperly.Abstractions;

            internal sealed record Exposure(float PrintExposure, int Width);
            internal sealed record Alternate(float {{member}});
            internal sealed record Film(float PrintExposure, int Width, Alternate {{container}});
            internal struct FilmParameters { public float {{field}}; public int width; }

            [Mapper(RequiredMappingStrategy = RequiredMappingStrategy.Target, PropertyNameMappingStrategy = PropertyNameMappingStrategy.{{strategy}})]
            internal static partial class ParameterMaps {
                [{|TRZ1303:MapProperty(nameof(Exposure.PrintExposure), nameof(FilmParameters.{{field}}))|}]
                [MapProperty(nameof(Exposure.Width), nameof(FilmParameters.width))]
                internal static partial FilmParameters Map(Exposure source);

                [MapProperty(nameof(Film.PrintExposure), nameof(FilmParameters.{{field}}))]
                [MapProperty(nameof(Film.Width), nameof(FilmParameters.width))]
                internal static partial FilmParameters Map(Film source);
            }
            """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
