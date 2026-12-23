using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScriptRunnerTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task TheConcreteCommandThatDropsTheInheritedStyleOwnsTheFinding()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.Commands;

        [CommandStyle(Style.Hidden | Style.ScriptRunner)]
        internal abstract class Drawing : Command {
            protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) {
                Action draw = () => RhinoApp.RunScript("_Line", true);
                RhinoApp.InvokeOnUiThread(draw);
                return Result.Success;
            }
        }

        [CommandStyle(Style.Hidden | Style.DoNotRepeat)]
        internal sealed class {|#0:Stripped|} : Drawing {
            public override string EnglishName => "Stripped";
        }

        internal sealed class Inherited : Drawing {
            public override string EnglishName => "Inherited";
        }
        """,
        Diagnostic("TRH0102").WithLocation(0).WithArguments("Stripped"));

    [Fact]
    public Task SubscribingAHandlerDoesNotRunItsScriptInsideTheCommand()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino;
        using Rhino.Commands;

        internal sealed class Deferred : Command {
            public override string EnglishName => "Deferred";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                RhinoApp.Idle += Draw;
                return Result.Success;
            }

            private static void Draw(object? sender, EventArgs args) => RhinoApp.RunScript("_Circle", true);
        }
        """);
}
