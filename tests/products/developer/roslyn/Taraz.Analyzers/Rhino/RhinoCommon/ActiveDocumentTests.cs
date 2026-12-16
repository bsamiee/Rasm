extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ActiveDocumentTests : CSharpCodeFixVerifier<ActiveDocumentRule> {
    [Fact]
    public Task ReplacesTheActiveDocumentWithTheCommandDocument() => VerifyCodeFixAsync(
        """
        using Rhino;
        using Rhino.Commands;

        internal abstract class Report : Command {
            public override string EnglishName => "Report";
        }

        internal sealed class Count : Report {
            protected override Result RunCommand(RhinoDoc doc, RunMode mode)
                => {|TRZ2004:RhinoDoc.ActiveDoc|}?.Objects.Count == 0 ? Result.Nothing : Result.Success;
        }
        """,
        """
        using Rhino;
        using Rhino.Commands;

        internal abstract class Report : Command {
            public override string EnglishName => "Report";
        }

        internal sealed class Count : Report {
            protected override Result RunCommand(RhinoDoc doc, RunMode mode)
                => doc?.Objects.Count == 0 ? Result.Nothing : Result.Success;
        }
        """);

    [Fact]
    public Task ReplacesTheMainWindowWithTheWindowOfTheEventDocument() => VerifyCodeFixAsync(
        """
        using Rhino;
        using Rhino.UI;

        internal static class Titles {
            internal static void Watch() => RhinoDoc.EndOpenDocument += static (_, e) => {|TRZ2004:RhinoEtoApp.MainWindow|}.Title = e.FileName;
        }
        """,
        """
        using Rhino;
        using Rhino.UI;

        internal static class Titles {
            internal static void Watch() => RhinoDoc.EndOpenDocument += static (_, e) => RhinoEtoApp.MainWindowForDocument(e.Document).Title = e.FileName;
        }
        """);

    [Fact]
    public Task ReportsAnOverloadActingOnTheActiveDocumentWithoutAFix() => VerifyUnfixedAsync(
        """
        using Rhino;
        using Rhino.Commands;
        using Rhino.Geometry;

        internal sealed class Draw : Command {
            public override string EnglishName => "Draw";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode)
                => {|#0:RhinoApp.RunScript("_Line", false)|} ? Result.Success : Result.Failure;
        }

        internal static class Sweeps {
            internal static Brep[] Swept(RhinoDoc doc, Curve rail, Curve shape)
                => {|#1:new SweepOneRail { SweepTolerance = doc.ModelAbsoluteTolerance }.PerformSweep(rail, shape)|};

            internal static Brep[] Toleranced(RhinoDoc doc, Curve rail, Curve shape)
                => new SweepOneRail { SweepTolerance = doc.ModelAbsoluteTolerance, AngleToleranceRadians = doc.ModelAngleToleranceRadians }.PerformSweep(rail, shape);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoApp.RunScript", "doc"),
        Diagnostic().WithLocation(1).WithArguments("SweepOneRail.PerformSweep", "doc"));

    [Fact]
    public Task KeepsComparisonsDeferredReadsAndMembersWithNoDocument() => VerifyAnalyzerAsync(
        """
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
            internal static int Active() => RhinoDoc.ActiveDoc?.Objects.Count ?? 0;
        }
        """);
}
