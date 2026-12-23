using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Documents;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UncommittedChangeTests : CodeFixVerifier<UncommittedChangeRule, RhinoCodeFix, CSharpCodeFixTest<UncommittedChangeRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AThrowBetweenTheEditAndItsCommitLosesTheEdit()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;

        internal static class Edits {
            internal static void Rename(RhinoDoc doc, Guid id, Action notify) {
                RhinoObject found = doc.Objects.FindId(id);
                {|#0:found.Attributes.Name = "Room"|};
                notify();
                found.CommitChanges();
            }

            internal static void RenameEvenIfNotificationFails(RhinoDoc doc, Guid id, Action notify) {
                RhinoObject found = doc.Objects.FindId(id);
                found.Attributes.Name = "Room";
                try {
                    notify();
                } finally {
                    found.CommitChanges();
                }
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ObjectAttributes.Name", "found", "RhinoObject.CommitChanges"));

    [Fact]
    public Task CommittingAnotherObjectOrAnEarlierEditLeavesTheNewAttributesUncommitted()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;

        internal static class Layers {
            internal static void Rename(RhinoDoc doc, Guid first, Guid second) {
                RhinoObject left = doc.Objects.FindId(first);
                RhinoObject right = doc.Objects.FindId(second);
                ObjectAttributes attributes = left.Attributes;
                left.CommitChanges();
                {|#0:attributes.Name = "Wall"|};
                right.CommitChanges();
            }

            internal static bool Save(RhinoDoc doc, Guid id) {
                RhinoObject found = doc.Objects.FindId(id);
                ObjectAttributes attributes = found.Attributes;
                attributes.Name = "Wall";
                return doc.Objects.ModifyAttributes(found.Id, attributes, true);
            }

            internal static ObjectAttributes Detached(RhinoDoc doc, Guid id) {
                ObjectAttributes copy = doc.Objects.FindId(id).Attributes.Duplicate();
                copy.Name = "Wall";
                return copy;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ObjectAttributes.Name", "left", "RhinoObject.CommitChanges"));

    [Fact]
    public Task ACommitOnOnlyOneExitLosesTheGeometryOnTheOther()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;
        using Rhino.Geometry;

        internal static class Curves {
            internal static void Reverse(RhinoDoc doc, Guid id, bool save) {
                RhinoObject found = doc.Objects.FindId(id);
                {|#0:((Curve)found.Geometry).Reverse()|};
                if (save) found.CommitChanges();
            }

            internal static void Reverse(RhinoDoc doc, Guid id) {
                RhinoObject found = doc.Objects.FindId(id);
                ((Curve)found.Geometry).Reverse();
                found.CommitChanges();
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Curve.Reverse", "found", "RhinoObject.CommitChanges"));

    [Fact]
    public Task TheRightIdCannotCommitADifferentAttributeCopy()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.DocObjects;

        internal static class Names {
            internal static bool Save(RhinoDoc doc, Guid id) {
                RhinoObject found = doc.Objects.FindId(id);
                ObjectAttributes attributes = found.Attributes;
                ObjectAttributes before = attributes.Duplicate();
                {|TRH0206:attributes.Name = "New"|};
                return doc.Objects.ModifyAttributes(found.Id, before, true);
            }

            internal static ObjectAttributes Detached(RhinoDoc doc, Guid id) {
                RhinoObject found = doc.Objects.FindId(id);
                found.Attributes.SetUserString("Key", "Value");
                ObjectAttributes copy = found.Attributes;
                copy.EnsurePrivateCopy();
                copy.Name = "Detached";
                return copy;
            }
        }
        """);
}
