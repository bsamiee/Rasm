using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Documents;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ActiveDocumentTests : CodeFixVerifier<ActiveDocumentRule, RhinoCodeFix, CSharpCodeFixTest<ActiveDocumentRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task EachReplacementBindsTheDocumentInItsOwnScopeEvenWhenItsNameIsAKeyword()
        => VerifyCodeFixAsync("""
        using Rhino;
        using Rhino.UI;

        internal static class Views {
            internal static int Count(RhinoDoc @event)
                => @event.RuntimeSerialNumber != 0 ? {|#0:RhinoDoc.ActiveDoc|}?.Objects.Count ?? 0 : 0;

            internal static void Watch() => RhinoDoc.EndOpenDocument += static (_, e) => {|#1:RhinoEtoApp.MainWindow|}?.Title = e.FileName;
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("RhinoDoc.ActiveDoc", "event", "use `event`"),
            Diagnostic().WithLocation(1).WithArguments("RhinoEtoApp.MainWindow", "e.Document", "use `e.Document`"),
        ],
        """
        using Rhino;
        using Rhino.UI;

        internal static class Views {
            internal static int Count(RhinoDoc @event)
                => @event.RuntimeSerialNumber != 0 ? @event?.Objects.Count ?? 0 : 0;

            internal static void Watch() => RhinoDoc.EndOpenDocument += static (_, e) => RhinoEtoApp.MainWindowForDocument(e.Document)?.Title = e.FileName;
        }
        """);

    [Fact]
    public Task ImplicitDocumentOverloadsRequireAnExplicitChoiceOfArguments()
        => new CSharpCodeFixTest<ActiveDocumentRule, RhinoCodeFix> {
            TestCode = """
                using Rhino;
                using Rhino.Commands;
                using Rhino.Geometry;

                internal sealed class Draw : Command {
                    public override string EnglishName => "Draw";

                    protected override Result RunCommand(RhinoDoc doc, RunMode mode)
                        => {|#0:RhinoApp.RunScript("_Line", false)|} ? Result.Success : Result.Failure;
                }

                internal static class Sweeps {
                    internal static bool Addressed(RhinoDoc doc) => RhinoApp.RunScript(doc.RuntimeSerialNumber, "_Line", false);

                    internal static Brep[] Swept(RhinoDoc doc, Curve rail, Curve shape) {
                        SweepOneRail sweep = new() { SweepTolerance = doc.ModelAbsoluteTolerance };
                        if (rail.IsClosed) sweep.AngleToleranceRadians = doc.ModelAngleToleranceRadians;
                        return {|#1:sweep.PerformSweep(rail, shape)|};
                    }

                    internal static Brep[] Toleranced(RhinoDoc doc, Curve rail, Curve shape)
                        => new SweepOneRail { SweepTolerance = doc.ModelAbsoluteTolerance, AngleToleranceRadians = doc.ModelAngleToleranceRadians }.PerformSweep(rail, shape);
                }
                """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
            ExpectedDiagnostics = {
                Diagnostic().WithLocation(0).WithArguments("RhinoApp.RunScript", "doc", "use `doc`"),
                Diagnostic().WithLocation(1).WithArguments("SweepOneRail.PerformSweep", "doc", "set `AngleToleranceRadians` from the tolerances of `doc`"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheCommandDocumentDoesNotBelongToALaterIdleCallback()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Commands;

        internal sealed class Inspect : Command {
            public override string EnglishName => "Inspect";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                if (RhinoDoc.ActiveDoc is null) return Result.Failure;
                if (doc == RhinoDoc.ActiveDoc) return Result.Success;
                if (doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber) return Result.Success;
                RhinoApp.Idle += static (_, _) => _ = RhinoDoc.ActiveDoc?.Objects.Count;
                return doc.Objects.Count > 0 ? Result.Success : Result.Failure;
            }
        }

        internal static class Counts {
            internal static int FromEither(RhinoDoc first, RhinoDoc second) => RhinoDoc.ActiveDoc?.Objects.Count ?? 0;
            internal static int Matched(RhinoDoc doc) => doc is RhinoDoc held ? held.Objects.Count : RhinoDoc.ActiveDoc?.Objects.Count ?? 0;
            internal static bool Current(RhinoDoc doc) => ReferenceEquals(doc, RhinoDoc.ActiveDoc);
        }
        """);
}
