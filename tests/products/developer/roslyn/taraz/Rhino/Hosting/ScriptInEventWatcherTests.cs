using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScriptInEventWatcherTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FollowsADeleteHandlerAcrossFilesButStopsAtTheIdleSubscription()
        => new CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix> {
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
            ExpectedDiagnostics = {
                Diagnostic("TRH0104").WithLocation(0).WithArguments("RhinoDoc.DeleteRhinoObject"),
                Diagnostic("TRH0104").WithLocation(1).WithArguments("RhinoDoc.DeleteRhinoObject"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);
}
