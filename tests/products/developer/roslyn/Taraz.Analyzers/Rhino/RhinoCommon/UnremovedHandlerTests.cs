extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnremovedHandlerTests : CSharpAnalyzerVerifier<UnremovedHandlerRule> {
    [Fact]
    public Task ReportsAnInstanceHandlerNeverRemoved() => VerifyAnalyzerAsync(
        """
        using System;
        using Eto.Forms;
        using Rhino;
        using Rhino.DocObjects;

        internal sealed class Watcher : IDisposable {
            internal Watcher() => {|#0:RhinoDoc.SelectObjects += Selected|};

            public void Dispose() { }

            private void Selected(object? sender, RhinoObjectSelectionEventArgs e) { }
        }

        internal sealed class Board : Panel {
            internal Board() => {|#1:RhinoApp.Idle += (_, _) => Invalidate()|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RhinoDoc.SelectObjects", "Watcher"),
        Diagnostic().WithLocation(1).WithArguments("RhinoApp.Idle", "Board"));

    [Fact]
    public Task KeepsRemovedStaticPassedAndLastingHandlers() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.Commands;
        using Rhino.DocObjects;

        internal sealed class Closed : IDisposable {
            internal Closed() => RhinoDoc.SelectObjects += Selected;

            public void Dispose() => RhinoDoc.SelectObjects -= Selected;

            private void Selected(object? sender, RhinoObjectSelectionEventArgs e) { }
        }

        internal sealed class Quiet : IDisposable {
            internal Quiet() => RhinoApp.Idle += Idled;

            public void Dispose() { }

            private static void Idled(object? sender, EventArgs e) { }
        }

        internal sealed class Relay : IDisposable {
            internal Relay(EventHandler idled) => RhinoApp.Idle += idled;

            public void Dispose() { }
        }

        internal sealed class Inspect : Command {
            internal Inspect() => RhinoDoc.SelectObjects += Selected;

            public override string EnglishName => "Inspect";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) => Result.Success;

            private void Selected(object? sender, RhinoObjectSelectionEventArgs e) { }
        }
        """);
}
