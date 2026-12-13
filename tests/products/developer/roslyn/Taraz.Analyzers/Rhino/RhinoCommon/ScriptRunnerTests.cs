using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScriptRunnerTests : CSharpAnalyzerVerifier<ScriptRunnerAnalyzer> {
    [Fact]
    public Task ReportsRunScriptWithoutScriptRunnerStyleIncludingBitwiseWithoutRunnerOverriddenBaseStyleAndUnsubscribedHandlers() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.Commands;

        [CommandStyle(Style.ScriptRunner)]
        internal abstract class ScriptedBase : Command;

        internal sealed class PlainCommand : Command {
            public override string EnglishName => "Plain";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) => {|#0:RhinoApp.RunScript("_Line", true)|} ? Result.Success : Result.Failure;
        }

        [CommandStyle(Style.Hidden | Style.DoNotRepeat)]
        internal sealed class HiddenOnlyCommand : Command {
            public override string EnglishName => "HiddenOnly";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) => {|#1:RhinoApp.RunScript("_Line", true)|} ? Result.Success : Result.Failure;
        }

        [CommandStyle(Style.Hidden)]
        internal sealed class StrippedBaseCommand : ScriptedBase {
            public override string EnglishName => "Stripped";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) => {|#2:RhinoApp.RunScript("_Line", true)|} ? Result.Success : Result.Failure;
        }

        internal sealed class UnsubscribedDelegateCommand : Command {
            public override string EnglishName => "Unsubscribed";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                Action run = () => {|#3:RhinoApp.RunScript("_Line", true)|};
                run();
                return Result.Success;
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("PlainCommand"),
        Diagnostic().WithLocation(1).WithArguments("HiddenOnlyCommand"),
        Diagnostic().WithLocation(2).WithArguments("StrippedBaseCommand"),
        Diagnostic().WithLocation(3).WithArguments("UnsubscribedDelegateCommand"));

    [Fact]
    public Task IgnoresScriptRunnerStyleDirectBitwiseOrInheritedDeferredEventHandlersAndNonCommands() => VerifyAnalyzerAsync(
        """
        using System;
        using Rhino;
        using Rhino.Commands;

        [CommandStyle(Style.ScriptRunner)]
        internal abstract class ScriptedBase : Command;

        [CommandStyle(Style.Hidden | Style.ScriptRunner)]
        internal sealed class BitwiseScriptRunnerCommand : Command {
            public override string EnglishName => "Bitwise";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) => RhinoApp.RunScript("_Line", true) ? Result.Success : Result.Failure;
        }

        internal sealed class InheritedScriptRunnerCommand : ScriptedBase {
            public override string EnglishName => "Inherited";
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) => RhinoApp.RunScript("_Line", true) ? Result.Success : Result.Failure;
        }

        internal sealed class DeferredHandlerCommand : Command {
            public override string EnglishName => "Deferred";

            protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
                RhinoApp.Idle += (_, _) => _ = RhinoApp.RunScript("_Line", true);
                RhinoApp.Idle += OnIdle;
                void LocalIdle(object? sender, EventArgs args) => _ = RhinoApp.RunScript("_Circle", true);
                RhinoApp.Idle += LocalIdle;
                return Result.Success;
            }

            private static void OnIdle(object? sender, EventArgs args) => _ = RhinoApp.RunScript("_Box", true);
        }

        internal static class PlainUtility {
            internal static bool Run() => RhinoApp.RunScript("_Line", true);
        }
        """);
}
