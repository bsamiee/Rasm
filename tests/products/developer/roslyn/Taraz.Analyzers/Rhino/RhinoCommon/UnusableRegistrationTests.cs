extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnusableRegistrationTests : CSharpAnalyzerVerifier<UnusableRegistrationRule> {
    [Fact]
    public Task ReportsAConduitNeverEnabledAndAPanelRhinoCannotConstruct() => VerifyAnalyzerAsync(
        """
        using System.Drawing;
        using Rhino.Display;
        using Rhino.PlugIns;
        using Rhino.UI;

        internal sealed class Overlay : DisplayConduit;

        internal sealed class Sheet(int rows) {
            internal int Rows { get; } = rows;
        }

        internal static class Shown {
            internal static Overlay Drawn() => {|#0:new Overlay()|};

            internal static void Docked(PlugIn plugIn, Icon icon) => Panels.RegisterPanel(plugIn, {|#1:typeof(Sheet)|}, "Sheet", icon);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("new Overlay()", "Overlay", "is never enabled", "never draws it"),
        Diagnostic().WithLocation(1).WithArguments("Panels.RegisterPanel", "Sheet", "is not public with a public constructor taking a `RhinoDoc`, a `uint`, or nothing", "never opens it"));

    [Fact]
    public Task KeepsAnEnabledConduitAndAPanelRhinoCanConstruct() => VerifyAnalyzerAsync(
        """
        using Rhino;
        using System.Drawing;
        using Rhino.Display;
        using Rhino.PlugIns;
        using Rhino.UI;

        internal sealed class Overlay : DisplayConduit;

        public sealed class Sheet(RhinoDoc document) {
            public RhinoDoc Document { get; } = document;
        }

        internal static class Shown {
            internal static Overlay Drawn() => new Overlay { Enabled = true };

            internal static void Docked(PlugIn plugIn, Icon icon) => Panels.RegisterPanel(plugIn, typeof(Sheet), "Sheet", icon);
        }
        """);
}
