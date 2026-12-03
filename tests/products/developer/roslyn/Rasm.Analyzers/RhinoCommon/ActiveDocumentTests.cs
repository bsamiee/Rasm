using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ActiveDocumentTests : CSharpCodeFixVerifier<ActiveDocumentAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsActiveDocReadInAnOverrideRhinoPassesADocumentAndIgnoresComparedDeferredAndOwnMemberReads() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.Commands;

        internal sealed class Counted : Command {
            public override string EnglishName => "Counted";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                Func<uint> later = () => RhinoDoc.ActiveDoc.RuntimeSerialNumber;
                return doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber && {|RASM2004:RhinoDoc.ActiveDoc|}.Objects.Count > later() ? Result.Success : Result.Failure;
            }

            private static int Objects(RhinoDoc doc) => doc == RhinoDoc.ActiveDoc ? 0 : RhinoDoc.ActiveDoc.Objects.Count;
        }
        """);
}
