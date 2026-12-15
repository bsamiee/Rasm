using Riok.Mapperly;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Mapperly;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RedundantMemberMappingTests : CSharpCodeFixVerifier<RedundantMemberMappingRule> {
    [Fact]
    public Task ReportsMatchingNamesAndKeepsExplicitConversion() => VerifyAsync(new() {
        Generators = [typeof(MapperGenerator)],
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
                [{|#0:MapProperty(nameof(Category.Id), nameof(CategoryRow.Id))|}]
                [{|#1:MapProperty(target: nameof(CategoryRow.Name), source: nameof(Category.Name))|}]
                [MapProperty(nameof(Category.ThreadHash), nameof(CategoryRow.ThreadHash), Use = nameof(Normalize))]
                [MapProperty(nameof(Category.ParentId), nameof(CategoryRow.Parent))]
                internal static partial CategoryRow Map(Category source);

                [UserMapping(Default = false)]
                private static string Normalize(string hash) => hash.ToLowerInvariant();
            }
            """,
    }, [
        Diagnostic().WithLocation(0).WithArguments("Id", "Id"),
        Diagnostic().WithLocation(1).WithArguments("Name", "Name"),
    ]);

    [Fact]
    public Task UsesTheEffectiveNamingStrategy() => VerifyAsync(new() {
        Generators = [typeof(MapperGenerator)],
        TestCode =
            """
            using Riok.Mapperly.Abstractions;

            [assembly: MapperDefaults(PropertyNameMappingStrategy = PropertyNameMappingStrategy.CaseInsensitive)]

            internal sealed record Counter(int Value);
            internal struct CounterRow { public int value; }

            [Mapper]
            internal static partial class UsesAssemblyStrategy {
                [{|#0:MapProperty(nameof(Counter.Value), nameof(CounterRow.value))|}]
                internal static partial CounterRow Map(Counter source);
            }

            [Mapper(PropertyNameMappingStrategy = PropertyNameMappingStrategy.CaseSensitive)]
            internal static partial class RequiresExplicitMap {
                [MapProperty(nameof(Counter.Value), nameof(CounterRow.value))]
                internal static partial CounterRow Map(Counter source);
            }
            """,
    }, [Diagnostic().WithLocation(0).WithArguments("Value", "value")]);

    [Theory]
    [InlineData("SnakeCase", "print_exposure", "print", "exposure")]
    [InlineData("UpperSnakeCase", "PRINT_EXPOSURE", "PRINT", "EXPOSURE")]
    public Task PreservesAPreferredNestedSnakeCaseSource(string strategy, string field, string container, string member) => VerifyAsync(new() {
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
                [{|#0:MapProperty(nameof(Exposure.PrintExposure), nameof(FilmParameters.{{field}}))|}]
                [MapProperty(nameof(Exposure.Width), nameof(FilmParameters.width))]
                internal static partial FilmParameters Map(Exposure source);

                [MapProperty(nameof(Film.PrintExposure), nameof(FilmParameters.{{field}}))]
                [MapProperty(nameof(Film.Width), nameof(FilmParameters.width))]
                internal static partial FilmParameters Map(Film source);
            }
            """,
    }, [Diagnostic().WithLocation(0).WithArguments("PrintExposure", field)]);

    [Fact]
    public Task DeletesAMappingTheNamingStrategyAlreadyMakes() => VerifyAsync(new() {
        Generators = [typeof(MapperGenerator)],
        TestCode =
            """
            using Riok.Mapperly.Abstractions;

            internal sealed record Category(int Id, string Name);
            internal struct CategoryRow {
                public int Id;
                public string Name;
            }

            [Mapper]
            internal static partial class Categories {
                [{|#0:MapProperty(nameof(Category.Id), nameof(CategoryRow.Id))|}]
                internal static partial CategoryRow Map(Category source);
            }
            """,
        FixedCode =
            """
            using Riok.Mapperly.Abstractions;

            internal sealed record Category(int Id, string Name);
            internal struct CategoryRow {
                public int Id;
                public string Name;
            }

            [Mapper]
            internal static partial class Categories {
                internal static partial CategoryRow Map(Category source);
            }
            """,
    }, Diagnostic().WithLocation(0).WithArguments("Id", "Id"));
}
