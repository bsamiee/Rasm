extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnbudgetedParallelTests : CSharpAnalyzerVerifier<UnbudgetedParallelRule> {
    private const string Fixture = """
        using System.Threading;
        using System.Threading.Tasks;
        using Grasshopper2.Components;
        using Grasshopper2.Parallel;
        using Grasshopper2.UI;

        internal abstract class Fixture : Component {
            protected Fixture() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }
        }

        """;

    [Fact]
    public Task ReportsParallelForInsideProcess()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Looping : Fixture {
            protected override void Process(IDataAccess access) => Parallel.{|#0:For(0, 8, static _ => { })|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Parallel.For"));

    [Fact]
    public Task ReportsParallelForInAHelperProcessCalls()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Looping : Fixture {
            protected override void Process(IDataAccess access) => Batch.Spread();
        }

        internal static class Batch {
            internal static void Spread() => Parallel.{|#0:For(0, 8, static _ => { })|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Parallel.For"));

    [Fact]
    public Task KeepsParallelBudgetInsideProcessAndParallelForOutsideASolve()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Looping : Fixture {
            protected override void Process(IDataAccess access) => ParallelBudget.For(0, 8, CancellationToken.None, static _ => { });
        }

        internal static class Batch {
            internal static void Run() => Parallel.For(0, 8, static _ => { });
        }
        """);
}
