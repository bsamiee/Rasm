using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ActiveDocumentTests : CSharpAnalyzerVerifier<ActiveDocumentAnalyzer> {
    [Fact]
    public Task ReportsActiveDocInDirectAndInheritedRhinoOverridesAndIgnoresComparisonsNameofDeferredAndProjectBaseOverrides() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.Commands;

        internal abstract class CustomCommand : Command {
            public override string EnglishName => "Custom";
        }

        internal sealed class DirectCommand : Command {
            public override string EnglishName => "Direct";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                Func<uint> lambda = () => RhinoDoc.ActiveDoc.RuntimeSerialNumber;
                int Local() => RhinoDoc.ActiveDoc.Objects.Count;
                string label = nameof(RhinoDoc.ActiveDoc);
                bool same = doc == RhinoDoc.ActiveDoc || doc != RhinoDoc.ActiveDoc;
                bool serial = doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber;
                return same && serial && label.Length > 0 && ({|#0:RhinoDoc.ActiveDoc|}?.Objects.Count ?? 0) > lambda() + Local()
                    ? Result.Success
                    : Result.Failure;
            }
        }

        internal sealed class InheritedCommand : CustomCommand {
            protected override Result RunCommand(RhinoDoc currentDoc, RunMode mode) =>
                {|#1:RhinoDoc.ActiveDoc|}.Objects.Count > 0 ? Result.Success : Result.Failure;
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
