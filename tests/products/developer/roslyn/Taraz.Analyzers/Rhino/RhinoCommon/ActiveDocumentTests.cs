using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ActiveDocumentTests : CSharpAnalyzerVerifier<ActiveDocumentAnalyzer> {
    [Fact]
    public Task UsesTheCommandDocumentForModelStateEvenInsideAComparison() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.Commands;

        internal abstract class CustomCommand : Command {
            public override string EnglishName => "Custom";
        }

        internal sealed class DirectCommand : Command {
            public override string EnglishName => "Direct";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode)
                => {|#0:RhinoDoc.ActiveDoc|}?.Objects.Count == 0 ? Result.Nothing : Result.Success;
        }

        internal sealed class InheritedCommand : CustomCommand {
            protected override Result RunCommand(RhinoDoc currentDoc, RunMode mode) {
                if (RhinoDoc.ActiveDoc is null) return Result.Failure;
                if (currentDoc == RhinoDoc.ActiveDoc) return Result.Success;
                if (currentDoc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber) return Result.Success;
                RhinoApp.Idle += static (_, _) => _ = RhinoDoc.ActiveDoc?.Objects.Count;
                return {|#1:RhinoDoc.ActiveDoc|}?.Objects.Count > 0 ? Result.Success : Result.Failure;
            }
        }

        internal abstract class ProjectBase {
            protected abstract int Count(RhinoDoc doc);
        }

        internal sealed class ProjectDerived : ProjectBase {
            protected override int Count(RhinoDoc doc) => doc == RhinoDoc.ActiveDoc ? 0 : RhinoDoc.ActiveDoc.Objects.Count;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("doc"),
        Diagnostic().WithLocation(1).WithArguments("currentDoc"));
}
