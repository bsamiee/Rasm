extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UiThreadSolveTests : CSharpAnalyzerVerifier<UiThreadSolveRule> {
    [Fact]
    public Task ReportsStartWaitFromACommandAnEtoHandlerAndADispatchedDelegate()
        => VerifyAnalyzerAsync("""
        using Eto.Forms;
        using Grasshopper2.Doc;
        using Rhino;
        using Rhino.Commands;

        internal sealed class Solve(SolutionServer server) : Rhino.Commands.Command {
            public override string EnglishName => "Solve";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                {|#0:server.StartWait()|};
                return Result.Success;
            }
        }

        internal sealed class Wiring(SolutionServer server) {
            internal void Wire(Button button) => button.Click += (_, _) => {|#1:server.StartWait()|};
        }

        internal static class Dispatched {
            internal static void Run(SolutionServer server) => Application.Instance.AsyncInvoke(() => {|#2:server.StartWait()|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("SolutionServer.StartWait", "Solve.RunCommand"),
        Diagnostic().WithLocation(1).WithArguments("SolutionServer.StartWait", "Wiring.Wire"),
        Diagnostic().WithLocation(2).WithArguments("SolutionServer.StartWait", "Dispatched.Run"));

    [Fact]
    public Task KeepsStartAndAStartWaitOnAPoolThread()
        => VerifyAnalyzerAsync("""
        using System.Threading.Tasks;
        using Grasshopper2.Doc;
        using Rhino;
        using Rhino.Commands;

        internal sealed class Solve(SolutionServer server) : Command {
            public override string EnglishName => "Solve";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                _ = server.Start();
                _ = Task.Run(() => server.StartWait());
                return Result.Success;
            }
        }
        """);
}
