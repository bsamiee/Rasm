using Riok.Mapperly;
using Taraz.CSharp.Mapperly;
using Xunit;

namespace Taraz.Tests.CSharp.Mapperly.MappingDeclaration;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WrappedMappingResultTests : CSharpRuleTest<MappingDeclarationRule> {
    [Fact]
    public Task MapperDiscoveryAppliesToBothInputsAndResultsButExcludesIgnoredMethods()
        => VerifyGeneratedAsync(
            [typeof(MapperGenerator)],
            """
            using LanguageExt;
            using Riok.Mapperly.Abstractions;

            [assembly: MapperDefaults(AutoUserMappings = false)]

            internal sealed record Ready(int Count);
            internal sealed record Snapshot(int Count);
            internal sealed record Job(IO<int> Work);
            internal sealed record Request(Ready Item);
            internal sealed record Response(Fin<Snapshot> Item);

            [Mapper(AutoUserMappings = true, RequiredMappingStrategy = RequiredMappingStrategy.Target)]
            internal static partial class Enabled {
                internal static partial Response Map(Request source);

                private static {|TNET1202:Fin<Snapshot>|} Convert(Ready item) => new Snapshot(item.Count);

                [UserMapping(Ignore = true)]
                internal static Fin<Snapshot> Ignored(Snapshot snapshot) => snapshot;
            }

            [Mapper]
            internal static partial class Disabled {
                internal static Fin<Snapshot> Helper(Ready item) => new Snapshot(item.Count);

                [UserMapping]
                internal static {|TNET1202:Fin<Snapshot>|} Included(Snapshot snapshot) => snapshot;

                [UserMapping]
                internal static int Execute(Job input) => {|TNET1202:input.Work.Run()|};

                [UserMapping]
                internal static string Inspect(Job input) => input.Work.GetType().Name;

                [UserMapping]
                internal static int Count({|TNET1202:Fin<int>|} input) => input.IfFail(0);
            }
            """);
}
