using Riok.Mapperly;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Mapperly;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class WrappedMappingResultTests : CSharpAnalyzerVerifier<WrappedMappingResultAnalyzer> {
    [Fact]
    public Task ReportsDiscoveredMappingAndIgnoresExcludedHelpers() => VerifyAsync(new() {
        Generators = [typeof(MapperGenerator)],
        TestCode =
            """
            using LanguageExt;
            using Riok.Mapperly.Abstractions;

            [assembly: MapperDefaults(AutoUserMappings = false)]

            internal sealed record Ready(int Count);
            internal sealed record Snapshot(int Count);
            internal sealed record Request(Ready Item);
            internal sealed record Response(Fin<Snapshot> Item);

            [Mapper(AutoUserMappings = true, RequiredMappingStrategy = RequiredMappingStrategy.Target)]
            internal static partial class Enabled {
                internal static partial Response Map(Request source);

                private static Fin<Snapshot> {|#0:Convert|}(Ready item) => new Snapshot(item.Count);

                [UserMapping(Ignore = true)]
                internal static Fin<Snapshot> Ignored(Snapshot snapshot) => snapshot;
            }

            [Mapper]
            internal static partial class Disabled {
                internal static Fin<Snapshot> Helper(Ready item) => new Snapshot(item.Count);

                [UserMapping]
                internal static Fin<Snapshot> {|#1:Included|}(Snapshot snapshot) => snapshot;
            }
            """,
    }, [
        Diagnostic().WithLocation(0).WithArguments("Fin"),
        Diagnostic().WithLocation(1).WithArguments("Fin"),
    ]);

    [Fact]
    public Task ReportsAReachableThrowEvenWhenItClaimsToBeUnreachable() => VerifyAsync(new() {
        Generators = [typeof(MapperGenerator)],
        TestCode =
            """
            using System.Diagnostics;
            using Riok.Mapperly.Abstractions;

            internal sealed record Source(int Count);
            internal sealed record Target(int Count);

            [Mapper]
            internal static partial class Counts {
                [UserMapping]
                internal static Target Map(Source source) => source.Count switch {
                    0 => new Target(0),
                    _ => {|#0:throw new UnreachableException()|},
                };
            }
            """,
    }, [Diagnostic().WithLocation(0).WithArguments("throw new UnreachableException()")]);
}
