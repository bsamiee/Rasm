extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HeadlessEventTests : CSharpAnalyzerVerifier<HeadlessEventRule> {
    [Fact]
    public Task ReportsAStaticDocumentEventInATypeThatMakesHeadlessDocuments() => VerifyAnalyzerAsync(
        """
        using Rhino;
        using Rhino.DocObjects;

        internal sealed class Batch {
            internal int Added { get; private set; }

            internal RhinoDoc Opened() {
                {|#0:RhinoDoc.AddRhinoObject += Counted|};
                return RhinoDoc.CreateHeadless(null);
            }

            private void Counted(object? sender, RhinoObjectEventArgs args) => Added++;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoDoc.AddRhinoObject", "RhinoDoc.CreateHeadless"));

    [Fact]
    public Task KeepsAStaticDocumentEventInATypeThatMakesNoHeadlessDocument() => VerifyAnalyzerAsync(
        """
        using Rhino;
        using Rhino.DocObjects;

        internal sealed class Watch {
            internal int Added { get; private set; }

            internal void Started() => RhinoDoc.AddRhinoObject += Counted;

            private void Counted(object? sender, RhinoObjectEventArgs args) => Added++;
        }
        """);
}
