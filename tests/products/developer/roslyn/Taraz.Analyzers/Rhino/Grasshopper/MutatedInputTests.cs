extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MutatedInputTests : CSharpAnalyzerVerifier<MutatedInputRule> {
    private const string Fixture = """
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using Rhino.Geometry;

        internal abstract class Fixture : Component {
            protected Fixture() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }
        }

        """;

    [Fact]
    public Task ReportsInputGeometryTranslatedInPlace()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Moving : Fixture {
            protected override void Process(IDataAccess access) {
                access.GetItem(0, out Curve curve);
                curve.{|#0:Translate(1.0, 0.0, 0.0)|};
                access.SetItem(0, curve);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Translate", "GetItem"));

    [Fact]
    public Task KeepsAChangeOnADuplicate()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Moving : Fixture {
            protected override void Process(IDataAccess access) {
                access.GetItem(0, out Curve curve);
                Curve moved = curve.DuplicateCurve();
                moved.Translate(1.0, 0.0, 0.0);
                access.SetItem(0, moved);
            }
        }
        """);
}
