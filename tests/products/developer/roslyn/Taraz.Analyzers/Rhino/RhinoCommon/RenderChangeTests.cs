using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RenderChangeTests : CSharpAnalyzerVerifier<RenderChangeAnalyzer> {
    [Fact]
    public Task RequiresAReleaseThatSurvivesFailedOrInterruptedWork() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using Rhino;
        using Rhino.Render;
        using static LanguageExt.Prelude;

        internal static class Edits {
            internal static IO<Unit> Table(RhinoDoc doc, IO<Unit> work)
                => IO.lift(() => doc.RenderMaterials.BeginChange(RenderContent.ChangeContexts.Program))
                >> {|#0:work.Finally(IO.lift(doc.RenderMaterials.EndChange))|};

            internal static IO<Unit> Content(RenderContent content, IO<Unit> work)
                => IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program))
                >> {|#1:work.Finally(IO.lift(() => content.EndChange()))|};

            internal static IO<Unit> Owned(RenderContent content, IO<Unit> work)
                => use(IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(content.EndChange))
                    .Uninterruptible().Bind(_ => work).Bracket();

            internal static IO<Unit> OtherContent(RenderContent left, RenderContent right, IO<Unit> work)
                => IO.lift(() => left.BeginChange(RenderContent.ChangeContexts.Program))
                >> {|#2:work.Finally(IO.lift(right.EndChange))|};

            internal static IO<Unit> Named(RenderContent content, IO<Unit> work) {
                IO<Unit> begin = IO.lift(() => content.BeginChange(RenderContent.ChangeContexts.Program));
                IO<Unit> end = IO.lift(content.EndChange);
                return begin >> {|#3:work.Finally(end)|};
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RenderMaterialTable.BeginChange", "RenderMaterialTable.EndChange"),
        Diagnostic().WithLocation(1).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
        Diagnostic().WithLocation(2).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"),
        Diagnostic().WithLocation(3).WithArguments("RenderContent.BeginChange", "RenderContent.EndChange"));
}
