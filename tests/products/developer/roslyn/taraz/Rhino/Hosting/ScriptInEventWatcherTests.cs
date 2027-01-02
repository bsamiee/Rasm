using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScriptInEventWatcherTests : RhinoRuleTest<CallReachabilityRule> {
    [Fact]
    public Task FollowsADeleteHandlerAcrossFilesButStopsAtTheIdleSubscription()
        => VerifyFilesAsync([
            ("Subscriptions.cs", """
            using System;
            using Eto.Forms;
            using Rhino;
            using Rhino.DocObjects;

            internal static partial class Automation {
                internal static void Subscribe() {
                    EventHandler<RhinoObjectEventArgs> handler = Deleted;
                    RhinoDoc.DeleteRhinoObject += handler;
                    RhinoDoc.DeleteRhinoObject += (_, _) => RhinoApp.Idle += (_, _) => RhinoApp.RunScript("_Box", false);
                    RhinoDoc.DeleteRhinoObject += (_, _) => Application.Instance.Invoke(() => {|#0:RhinoApp.RunMenuScript("_Line")|});
                    RhinoDoc.DeleteRhinoObject += (_, _) => Application.Instance.AsyncInvoke(() => RhinoApp.RunMenuScript("_Line"));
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
        ],
        Diagnostic("TRH0104").WithLocation(0).WithArguments("RhinoDoc.DeleteRhinoObject"),
        Diagnostic("TRH0104").WithLocation(1).WithArguments("RhinoDoc.DeleteRhinoObject"));

    [Fact]
    public Task CommandLineEventsExcludeCommandInputAndExecutedScripts()
        => VerifySourceAsync("""
            using LanguageExt;
            using Rhino;
            using Rhino.Input;

            internal static class Scripts {
                internal static void Subscribe() {
                    CommandLineEvents.Ready += (_, _) => {|TRH0104:RhinoApp.SendKeystrokes("_Point", false)|};
                    CommandLineEvents.Ready += (_, _) => Run();
                    CommandLineEvents.Ready += (_, _) => {|TRH0104:RhinoApp.PostEnterEvent(0, false)|};
                    CommandLineEvents.Ready += (_, _) => {|TRH0104:RhinoApp.PostCancelEvent(0)|};
                    CommandLineEvents.Ready += (_, _) => Script().Run();
                    CommandLineEvents.Ready += (_, _) => IO.lift(() => {|TRH0104:RhinoApp.RunScript("_Point", false)|}).Map(x => x).Run();
                    CommandLineEvents.Ready += (_, _) => IO.pure(1).Map(x => RhinoApp.RunScript("_Circle", false));
                    CommandLineEvents.GetCompleted += (_, _) => {
                        var effect = IO.lift(() => {|TRH0104:RhinoApp.RunScript(0, "_Line", false)|});
                        effect.Run();
                    };
                    CommandLineEvents.Ready += (_, _) => {
                        var later = IO.lift(() => RhinoApp.RunScript("_Point", false));
                        RhinoApp.Idle += (_, _) => later.Run();
                    };
                }

                private static IO<bool> Script() => IO.lift(() => {|TRH0104:RhinoApp.RunScript("_Zoom", false)|});
                private static void Run() => {|TRH0104:RhinoApp.RunMenuScript("_Circle")|};
            }
            """);
}
