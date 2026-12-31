using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Execution;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BackgroundControlTests : CodeFixVerifier<CallReachabilityRule, RhinoCodeFix, CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task DispatchProtectsOnlyWorkThatStaysOnTheUiThread()
        => VerifyAnalyzerAsync("""
        using System.Threading;
        using System.Threading.Tasks;
        using Eto.Forms;
        using Rhino.Runtime;
        using Rhino.Runtime.InProcess;

        internal static class Status {
            internal static bool Queue(Label label) => ThreadPool.QueueUserWorkItem(_ => Clear(label));

            private static void Clear(Label label) {
                Application.Instance.Invoke(() => label.Text = "ready");
                {|#0:label.Text|} = "done";
            }

            internal static void Start(RhinoCore core) => Application.Instance.AsyncInvoke(() => {
                Application.Instance.RunIteration();
                _ = Task.Run(() => {
                    {|#1:core.DoEvents()|};
                    {|#2:Application.Instance.RunIteration()|};
                });
            });
        }

        internal sealed class Startup : Skin {
            internal static RegisteredWaitHandle Open(WaitHandle ready)
                => ThreadPool.RegisterWaitForSingleObject(ready, (_, _) => {|#3:OpenNewDocument(string.Empty)|},
                    null, Timeout.Infinite, executeOnlyOnce: true);
        }
        """,
        Diagnostic("TRH0502").WithLocation(0).WithArguments("label.Text", "ThreadPool.QueueUserWorkItem"),
        Diagnostic("TRH0502").WithLocation(1).WithArguments("core.DoEvents()", "Task.Run"),
        Diagnostic("TRH0502").WithLocation(2).WithArguments("Application.Instance.RunIteration()", "Task.Run"),
        Diagnostic("TRH0502").WithLocation(3).WithArguments("OpenNewDocument(string.Empty)", "ThreadPool.RegisterWaitForSingleObject"));

    [Fact]
    public Task ACallbackPassedToAReferencedProjectLeavesTheOtherCallsChecked()
        => new CSharpCodeFixTest<CallReachabilityRule, RhinoCodeFix> {
            TestCode = """
        using System.Threading.Tasks;
        using Eto.Forms;
        using Vendor;

        internal static class Status {
            internal static void Refresh(Label label) => Dispatch.Post(() => label.Text = "ready");

            internal static Task Load(Label label) => Task.Run(() => {|TRH0502:label.Text|} = "done");
        }
        """,
            TestState = {
                AdditionalProjects = {
                    ["Dependency"] = {
                        DocumentationMode = DocumentationMode.Parse,
                        Sources = { """
        using System;
        using Eto.Forms;

        namespace Vendor;

        public static class Dispatch {
            public static void Post(Action work) => Application.Instance.AsyncInvoke(work);
        }
        """ },
                    },
                },
                AdditionalProjectReferences = { "Dependency" },
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AWatcherMustDispatchTheDocumentWriteEvenWhenTheUiUpdateIsDispatched()
        => VerifyAnalyzerAsync("""
        using Eto.Forms;
        using Rhino;
        using Rhino.Geometry;

        internal static class History {
            internal static EventWatcher Subscribe(RhinoDoc doc, Label label) {
                EventWatcher watcher = new(includeHeadlessDocuments: true);
                watcher.DeleteRhinoObject += (_, _) => {
                    Application.Instance.AsyncInvoke(() => label.Text = "deleted");
                    Mark(doc);
                };
                watcher.UndeleteRhinoObject += (_, _) => Application.Instance.AsyncInvoke(() => doc.Objects.AddPoint(Point3d.Origin));
                return watcher;
            }

            internal static EventWatcher Interactive(Label label) {
                EventWatcher watcher = new(false);
                watcher.DeleteRhinoObject += (_, _) => label.Text = "ready";
                return watcher;
            }

            private static void Mark(RhinoDoc doc) => {|#0:doc.Objects.AddPoint(Point3d.Origin)|};
        }
        """,
        Diagnostic("TRH0502").WithLocation(0).WithArguments("doc.Objects.AddPoint(Point3d.Origin)", "EventWatcher.DeleteRhinoObject"));

    [Fact]
    public Task TheDefaultSchedulerNeedsAThreadGuardInsideTheCallback()
        => VerifyAnalyzerAsync("""
        using System.Threading;
        using System.Threading.Tasks;
        using Eto.Forms;
        using Rhino;

        internal static class Status {
            internal static Task Refresh(Label label)
                => Task.Factory.StartNew(() => {
                    if (RhinoApp.IsOnMainThread) label.Text = "ready";
                    else {|TRH0502:label.Text|} = "pending";
                }, CancellationToken.None, TaskCreationOptions.None, TaskScheduler.Default);
        }
        """);
}
