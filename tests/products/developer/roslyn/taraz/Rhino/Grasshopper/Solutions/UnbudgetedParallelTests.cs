using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Solutions;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnbudgetedParallelTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyParallelWorkReachedFromProcessMustShareTheSolutionBudget()
        => VerifyAnalyzerAsync("""
        using System.Linq;
        using System.Threading.Tasks;
        using Grasshopper2.Components;
        using Grasshopper2.Parallel;
        using Grasshopper2.UI;

        internal sealed class Samples(int[] values) : Component(Nomen.Empty) {
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) {
                ParallelBudget.For(0, values.Length, access.Solution.Token, static _ => { });
                Parallel.{|#0:For(0, values.Length, static _ => { })|};
                access.SetItem(1, Count(values));
                Parallel.{|TRH0605:Invoke(static () => { }, static () => { })|};
                _ = Parallel.{|TRH0605:ForEachAsync(values, static (_, _) => ValueTask.CompletedTask)|};
            }

            private static int Count(int[] input) => input.{|#1:AsParallel()|}.Count();

            internal static int Outside(int[] input) => input.AsParallel().Count();
        }
        """,
        Diagnostic("TRH0605").WithLocation(0).WithArguments("Parallel.For"),
        Diagnostic("TRH0605").WithLocation(1).WithArguments("ParallelEnumerable.AsParallel"));
}
