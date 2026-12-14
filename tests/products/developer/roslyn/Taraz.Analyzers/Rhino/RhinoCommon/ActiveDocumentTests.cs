using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ActiveDocumentTests : CSharpCodeFixVerifier<ActiveDocumentRule> {
    [Fact]
    public Task UsesTheSuppliedDocumentInAnInheritedCommand() => VerifyCodeFixAsync(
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
    public Task PreservesGuardsComparisonsAndDeferredReads() => VerifyAnalyzerAsync(
        """
        using Rhino;
        using Rhino.Commands;

        internal abstract class CustomCommand : Command {
            public override string EnglishName => "Custom";
        }

        internal sealed class InheritedCommand : CustomCommand {
            protected override Result RunCommand(RhinoDoc currentDoc, RunMode mode) {
                if (RhinoDoc.ActiveDoc is null) return Result.Failure;
                if (currentDoc == RhinoDoc.ActiveDoc) return Result.Success;
                if (currentDoc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber) return Result.Success;
                RhinoApp.Idle += static (_, _) => _ = RhinoDoc.ActiveDoc?.Objects.Count;
                return currentDoc.Objects.Count > 0 ? Result.Success : Result.Failure;
            }
        }

        internal abstract class ProjectBase {
            protected abstract int Count(RhinoDoc doc);
        }

        internal sealed class ProjectDerived : ProjectBase {
            protected override int Count(RhinoDoc doc) => doc == RhinoDoc.ActiveDoc ? 0 : RhinoDoc.ActiveDoc.Objects.Count;
        }
        """);
}
