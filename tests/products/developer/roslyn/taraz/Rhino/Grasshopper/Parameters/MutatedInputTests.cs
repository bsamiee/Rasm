using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Grasshopper.Parameters;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Parameters;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MutatedInputTests : CodeFixVerifier<MutatedInputRule, RhinoCodeFix, CSharpCodeFixTest<MutatedInputRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FollowingInputGeometryThroughACopyOfTheReferenceStopsOnlyAtADuplicate()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Data;
        using Grasshopper2.UI;
        using Rhino.Geometry;

        internal sealed class Moving : Component {
            internal Moving() : base(Nomen.Empty) { }
            protected override void AddInputs(InputAdder inputs) { }
            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) {
                if (access.GetItem(0, out Curve original)) {
                    Curve alias = original;
                    original = alias.DuplicateCurve();
                    original.Reverse();
                    alias.{|#0:Reverse()|};
                }
                if (access.GetTwig(1, out Twig<Curve> curves)) {
                    Curve first = curves.ItemAt(0);
                    first.DuplicateCurve().Reverse();
                    first.{|#1:Reverse()|};
                }
                if (access.GetTree(2, out Tree<Curve> tree)) {
                    foreach (Curve curve in tree.NonNullItems) {
                        curve.DuplicateCurve().Translate(1, 0, 0);
                        curve.{|#2:Translate(1, 0, 0)|};
                    }
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Reverse", "GetItem"),
        Diagnostic().WithLocation(1).WithArguments("Reverse", "GetTwig"),
        Diagnostic().WithLocation(2).WithArguments("Translate", "GetTree"));

    [Fact]
    public Task APropertyWriteThroughAnArrayCopyStillMutatesTheBorrowedCurve()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Data;
        using Rhino.Geometry;

        internal static class Parameters {
            internal static void Normalize(IDataAccess access) {
                if (!access.GetTwig(0, out Twig<Curve> curves)) return;
                Curve[] items = curves.ToItemArray(ToArrayMethod.Always);
                if (items.Length == 0) return;
                Curve original = items[0];
                Interval domain = new(0, 1);
                {|TRH0604:original.Domain|} = domain;
                original.DuplicateCurve().Domain = domain;
            }
        }
        """);
}
