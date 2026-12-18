using Microsoft.CodeAnalysis.Testing;
using Riok.Mapperly;
using Taraz.CSharp.Mapperly;
using Xunit;

namespace Taraz.Tests.CSharp.Mapperly.MappingDeclaration;

public sealed class WrappedMappingResultTests : CodeFixVerifier<WrappedMappingResultRule, CSharpCodeFix, CSharpCodeFixTest<WrappedMappingResultRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task MapperDiscoveryAppliesToBothInputsAndResultsButExcludesIgnoredMethods()
        => new CSharpCodeFixTest<WrappedMappingResultRule, CSharpCodeFix> {
            Generators = [typeof(MapperGenerator)],
            TestCode =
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

                private static {|TRZ1302:Fin<Snapshot>|} Convert(Ready item) => new Snapshot(item.Count);

                [UserMapping(Ignore = true)]
                internal static Fin<Snapshot> Ignored(Snapshot snapshot) => snapshot;
            }

            [Mapper]
            internal static partial class Disabled {
                internal static Fin<Snapshot> Helper(Ready item) => new Snapshot(item.Count);

                [UserMapping]
                internal static {|TRZ1302:Fin<Snapshot>|} Included(Snapshot snapshot) => snapshot;

                [UserMapping]
                internal static int Execute(Job input) => {|TRZ1302:input.Work.Run()|};

                [UserMapping]
                internal static string Inspect(Job input) => input.Work.GetType().Name;

                [UserMapping]
                internal static int Count({|TRZ1302:Fin<int>|} input) => input.IfFail(0);
            }
            """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
