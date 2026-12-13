using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DiscardedUndoSerialTests : CSharpAnalyzerVerifier<DiscardedUndoSerialAnalyzer> {
    [Fact]
    public Task RequiresTheSerialEvenWhenTheDocumentIsOptional() => VerifyAnalyzerAsync(
        """
        using Rhino;

        internal static class Edits {
            internal static void Unclosed(RhinoDoc? doc, string name) => doc?{|#0:.BeginUndoRecord(name)|};

            internal static void Closed(RhinoDoc? doc, string name) {
                uint? serial = doc?.BeginUndoRecord(name);
                if (serial is > 0) doc!.EndUndoRecord(serial.Value);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments(".BeginUndoRecord(name)"));
}
