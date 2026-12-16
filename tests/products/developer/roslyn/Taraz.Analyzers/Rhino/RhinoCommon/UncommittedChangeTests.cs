extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UncommittedChangeTests : CSharpAnalyzerVerifier<UncommittedChangeRule> {
    [Fact]
    public Task ReportsAChangeLeftUncommittedOnAPathOut() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.DocObjects;
        using Rhino.Geometry;

        internal static class Writes {
            internal static void Layered(RhinoDoc doc, Guid id) {
                RhinoObject found = doc.Objects.FindId(id);
                {|#0:found.Attributes.LayerIndex = 2|};
            }

            internal static void Reversed(RhinoDoc doc, Guid id, bool keep) {
                RhinoObject found = doc.Objects.FindId(id);
                {|#1:((Curve)found.Geometry).Reverse()|};
                if (keep) found.CommitChanges();
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ObjectAttributes.LayerIndex", "found"),
        Diagnostic().WithLocation(1).WithArguments("Curve.Reverse", "found"));

    [Fact]
    public Task KeepsCommittedChangesAndObjectsNoDocumentGave() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.DocObjects;

        internal static class Writes {
            internal static void Committed(RhinoDoc doc, Guid id) {
                RhinoObject found = doc.Objects.FindId(id);
                found.Attributes.LayerIndex = 2;
                found.CommitChanges();
            }

            internal static bool Modified(RhinoDoc doc, Guid id) {
                RhinoObject found = doc.Objects.FindId(id);
                found.Attributes.Name = "Wall";
                return doc.Objects.ModifyAttributes(found, found.Attributes, true);
            }

            internal static void Copied(RhinoDoc doc, Guid id) {
                ObjectAttributes copy = doc.Objects.FindId(id).Attributes.Duplicate();
                copy.LayerIndex = 2;
            }

            internal static void Supplied(RhinoObject held) => held.Attributes.LayerIndex = 2;
        }
        """);
}
