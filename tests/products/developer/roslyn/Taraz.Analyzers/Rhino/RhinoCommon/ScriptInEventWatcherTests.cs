extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class ScriptInEventWatcherTests : CSharpAnalyzerVerifier<ScriptRunnerRule> {
    [Fact]
    public Task FollowsADeleteHandlerAcrossFilesButStopsAtTheIdleSubscription()
        => VerifyAsync(new() {
            TestState = {
                Sources = {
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
                },
            },
        },
        Diagnostic("TRZ2022").WithLocation(0).WithArguments("RhinoDoc.DeleteRhinoObject"),
        Diagnostic("TRZ2022").WithLocation(1).WithArguments("RhinoDoc.DeleteRhinoObject"));
}
