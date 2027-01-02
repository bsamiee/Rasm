using Taraz.Rhino.Execution;
using Xunit;

namespace Taraz.Tests.Rhino.Execution;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BlockedReleaseTests : RhinoRuleTest<BlockedReleaseRule> {
    [Fact]
    public Task WaitingForPostedWorkInDisposeCanBlockTheThreadThatMustRunIt()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Threading.Tasks;
        using Eto.Forms;

        internal sealed class Preview(Action finish) : IDisposable {
            public void Dispose() {
                Task posted = Application.Instance.InvokeAsync(finish);
                if (posted.IsCompleted) {
                    posted.GetAwaiter().GetResult();
                    return;
                }
                _ = posted.Wait(TimeSpan.Zero);
                {|#0:posted.ConfigureAwait(false).GetAwaiter().GetResult()|};
            }
        }

        internal sealed class Status(Action finish) : IDisposable {
            public void Dispose() => _ = Application.Instance.InvokeAsync(finish);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("posted.ConfigureAwait(false).GetAwaiter().GetResult()", "`Dispose`"));

    [Fact]
    public Task SynchronousDispatchInAFinalizerBlocksOtherFinalizers()
        => VerifyAnalyzerAsync("""
        using System;
        using Eto.Forms;

        internal sealed class Preview : IDisposable {
            ~Preview() => Application.Instance.{|#0:Invoke(static () => { })|};
            public void Dispose() => Application.Instance.Invoke(static () => { });
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Application.Invoke", "a finalizer"));

    [Fact]
    public Task AFinalizerOnlyRunsDirectHelpersOnItsBranch()
        => VerifySourceAsync("""
            using System;
            using Eto.Forms;

            internal sealed class Preview : IDisposable {
                ~Preview() => Dispose(false);
                public void Dispose() => Dispose(true);
                private void Dispose(bool disposing) {
                    if (disposing) { Foreground(); return; }
                    Background();
                    Action later = () => Application.Instance.Invoke(() => { });
                }

                private void Foreground() => Application.Instance.Invoke(() => { });
                private void Background() => Application.Instance.{|TRH0109:Invoke(() => { })|};
            }
            """);

    [Fact]
    public Task EqualSetsOfTaskOriginsDoNotProveEqualTasks()
        => VerifySourceAsync("""
            using System;
            using Eto.Forms;

            internal sealed class Preview(bool choose) : IDisposable {
                public void Dispose() {
                    var a = Application.Instance.InvokeAsync(() => { });
                    var b = Application.Instance.InvokeAsync(() => { });
                    var x = choose ? a : b;
                    var y = choose ? b : a;
                    if (x.IsCompleted) {
                        x.Wait();
                        {|TRH0109:y.Wait()|};
                    }
                    var alias = a;
                    if (a.IsCompleted) alias.Wait();
                }
            }
            """);

    [Fact]
    public Task VirtualReleaseDispatchKeepsTheFinalizerBranchUntilYield()
        => VerifySourceAsync("""
            using System;
            using System.Threading.Tasks;
            using Eto.Forms;

            internal class Owner : IDisposable {
                ~Owner() => Dispose(false);
                public void Dispose() => Dispose(true);
                protected virtual void Dispose(bool disposing) {
                    if (disposing) Application.Instance.Invoke(() => { });
                    else Application.Instance.{|TRH0109:Invoke(() => { })|};
                    _ = Posted();
                }

                private static async Task Posted() {
                    await Task.Yield();
                    Application.Instance.Invoke(() => { });
                }
            }
            """);
}
