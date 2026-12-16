extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ScriptRunnerTests : CSharpAnalyzerVerifier<ScriptRunnerRule> {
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

        internal sealed class PropertyCommand : Command {
            public override string EnglishName => "Property";
            private static bool Started => {|#5:RhinoApp.RunScript("_Line", true)|};
            protected override Result RunCommand(RhinoDoc doc, RunMode mode) => Started ? Result.Success : Result.Failure;
        }

        [CommandStyle(Style.ScriptRunner)]
        internal abstract class ScriptedImplementation : Command {
            protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => {|#4:RhinoApp.RunScript("_Line", true)|} ? Result.Success : Result.Failure;
        }

        [CommandStyle(Style.Hidden)]
        internal sealed class HiddenDerivedCommand : ScriptedImplementation {
            public override string EnglishName => "HiddenDerived";
        }
        """,
        Diagnostic("TRZ2005").WithLocation(0).WithArguments("PlainCommand"),
        Diagnostic("TRZ2005").WithLocation(1).WithArguments("HiddenOnlyCommand"),
        Diagnostic("TRZ2005").WithLocation(2).WithArguments("StrippedBaseCommand"),
        Diagnostic("TRZ2005").WithLocation(3).WithArguments("UnsubscribedDelegateCommand"),
        Diagnostic("TRZ2005").WithLocation(4).WithArguments("HiddenDerivedCommand"),
        Diagnostic("TRZ2005").WithLocation(5).WithArguments("PropertyCommand"));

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

    [Fact]
    public Task RejectsDeleteWatchersAndFollowsNamedHandlersAcrossSourceFiles()
        => VerifyAsync(new() {
            TestState = {
                Sources = {
                    ("Subscriptions.cs", """
                    using System;
                    using Rhino;
                    using Rhino.DocObjects;

                    internal static partial class Automation {
                        internal static void Subscribe() {
                            EventHandler<RhinoObjectEventArgs> handler = Deleted;
                            RhinoDoc.DeleteRhinoObject += handler;
                            RhinoDoc.DeleteRhinoObject += (_, _) => RhinoApp.Idle += (_, _) => RhinoApp.RunScript("_Box", false);
                            RhinoDoc.DeleteRhinoObject += (_, _) => {|#0:RhinoApp.RunScript("_Line", false)|};
                        }
                    }
                    """),
                    ("Handlers.cs", """
                    using Rhino;
                    using Rhino.DocObjects;

                    internal static partial class Automation {
                        private static void Deleted(object? sender, RhinoObjectEventArgs deleted) => _ = Executed;

                        private static bool Executed => {|#1:RhinoApp.RunScript("_Circle", "Circle", false)|};
                    }
                    """),
                },
            },
        },
        Diagnostic("TRZ2022").WithLocation(0).WithArguments("RhinoDoc.DeleteRhinoObject"),
        Diagnostic("TRZ2022").WithLocation(1).WithArguments("RhinoDoc.DeleteRhinoObject"));
}
