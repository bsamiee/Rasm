using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Solutions;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UncancelledSolveTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task PollingInOneLoopCannotCancelTheNextLoop()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.UI;

        internal sealed class Samples : Component {
            internal Samples() : base(Nomen.Empty) { }
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) {
                if (!access.GetItem(0, out int count)) return;
                var token = access.Solution.Token;
                for (int i = 0; i < count; i++) {
                    token.ThrowIfCancellationRequested();
                    access.SetItem(0, i);
                }
                Append(access, count);
            }

            private static void Append(IDataAccess access, int count) {
                {|#0:for (int i = 0; i < count; i++) access.SetItem(1, i);|}
            }
        }
        """,
        Diagnostic("TRH0611").WithLocation(0).WithArguments("Samples.Process"));

    [Fact]
    public Task ASolutionCanCancelADataDependentLoopButAForeignTokenCannot()
        => VerifyAnalyzerAsync("""
        using System.Threading;
        using Grasshopper2.Components;
        using Grasshopper2.UI;

        internal sealed class Samples(CancellationToken stop) : Component(Nomen.Empty) {
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) {
                if (!access.GetItem(0, out int count)) return;
                {|#0:while (count > 0 && !stop.IsCancellationRequested) access.SetItem(0, --count);|}
                for (int i = 0; i < 3; i++) access.SetItem(1, i);
            }
        }
        """,
        Diagnostic("TRH0611").WithLocation(0).WithArguments("Samples.Process"));

    [Fact]
    public Task ReadingATokenWithoutCheckingItCannotStopTheLoop()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.UI;

        internal sealed class Samples : Component {
            internal Samples() : base(Nomen.Empty) { }
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) {
                if (!access.GetItem(0, out int count)) return;
                {|TRH0611:for (int i = 0; i < count; i++) {
                    _ = access.Solution.Token.CanBeCanceled;
                    access.SetItem(0, i);
                }|}
                for (int i = 0; i < count; i++) Publish(access, i);
            }

            private static void Publish(IDataAccess data, int value) {
                data.Solution.Token.ThrowIfCancellationRequested();
                data.SetItem(1, value);
            }
        }
        """);
}
