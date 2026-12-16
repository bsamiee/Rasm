extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SolveTests : CSharpAnalyzerVerifier<SolveRule> {
    private const string Fixture = """
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using Rhino;
        using Rhino.Geometry;

        internal abstract class Fixture : Component {
            protected Fixture() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }
        }

        """;

    [Fact]
    public Task ReportsADocumentWriteAndAnUncancelledLoopInProcess()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Writing(RhinoDoc document) : Fixture {
            protected override void Process(IDataAccess access) => _ = {|#0:document.Objects.AddPoint(Point3d.Origin)|};
        }

        internal sealed class Counting : Fixture {
            protected override void Process(IDataAccess access) {
                _ = access.GetItem(0, out int count);
                int total = 0;
                {|#1:for (int index = 0; index < count; index++) total += index;|}
                access.SetItem(0, total);
            }
        }
        """,
        Diagnostic("TRZ2310").WithLocation(0).WithArguments("document.Objects.AddPoint(Point3d.Origin)", "Writing.Process"),
        Diagnostic("TRZ2311").WithLocation(1).WithArguments("Counting.Process"));

    [Fact]
    public Task KeepsALoopThatReadsTheSolutionTokenAndOneWithAConstantBound()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Counting : Fixture {
            protected override void Process(IDataAccess access) {
                _ = access.GetItem(0, out int count);
                int total = 0;
                for (int index = 0; index < count && !access.Solution.Token.IsCancellationRequested; index++) total += index;
                for (int index = 0; index < 4; index++) total += index;
                access.SetItem(0, total);
            }
        }
        """);
}
