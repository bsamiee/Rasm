extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HostModeTests : CSharpCodeFixVerifier<HostModeRule> {
    [Fact]
    public Task ReportsTheMainFrameFlagOnlyWhenItDecidesDispatch()
        => VerifyAnalyzerAsync("""
        using System;
        using Eto.Forms;
        using Rhino;
        using Rhino.Runtime;

        internal static class Dispatch {
            internal static void MayRunInline(Action action) {
                bool needsDispatch = RhinoApp.InvokeRequired;
                if (needsDispatch is false) {
                    action();
                    return;
                }
                {|#0:Application.Instance.Invoke(action)|};
            }

            internal static void Guarded(Action action) {
                if (RhinoApp.InvokeRequired == true)
                    {|#1:RhinoApp.InvokeOnUiThread(action)|};
            }

            internal static void OutsideRhinoInside(Action action) {
                if (!HostUtils.RunningAsRhinoInside && RhinoApp.InvokeRequired)
                    RhinoApp.InvokeOnUiThread(action);
            }

            internal static void UsesTheActualThread(Action action) {
                if (!RhinoApp.IsOnMainThread)
                    Application.Instance.Invoke(action);
            }

            internal static void UsesTheActualThreadButWrongDispatcher(Action action) {
                if (!RhinoApp.IsOnMainThread)
                    {|#2:RhinoApp.InvokeOnUiThread(action)|};
            }

            internal static Action GatedCreation(Action work)
                => RhinoApp.InvokeRequired ? () => Application.Instance.Invoke(work) : work;

            internal static bool ReportsMainFrameState() => RhinoApp.InvokeRequired;
        }
        """,
        Diagnostic("TRZ2024").WithLocation(0).WithArguments("Application.Invoke"),
        Diagnostic("TRZ2024").WithLocation(1).WithArguments("RhinoApp.InvokeOnUiThread"),
        Diagnostic("TRZ2024").WithLocation(2).WithArguments("RhinoApp.InvokeOnUiThread"));

    [Fact]
    public Task DistinguishesACompleteUnattendedGuardFromEitherModeAlone()
        => VerifyAnalyzerAsync("""
        using Eto.Forms;
        using Rhino;

        internal static class Prompts {
            internal static void MissesBatch(Dialog notice, bool showing) {
                bool headless = RhinoApp.IsRunningHeadless;
                if (headless || !showing) return;
                {|#0:notice.ShowModal()|};
            }

            internal static void MissesHeadless(Grasshopper2.UI.ErrorFeedback.Error notice) {
                if (RhinoApp.IsRunningBatchMode == false)
                    {|#1:notice.ShowModal()|};
            }

            internal static void Both(Dialog<int> notice) {
                if (RhinoApp.IsRunningHeadless || RhinoApp.IsRunningBatchMode) return;
                _ = notice.ShowModal();
            }

            internal static void Unattended(Dialog notice) {
                if (RhinoApp.IsRunningHeadless || RhinoApp.IsRunningUnattended) return;
                notice.ShowModal();
            }

            internal static void Combined(Dialog notice, bool useUnifiedGuard) {
                if (RhinoApp.IsRunningHeadless) return;
                if (useUnifiedGuard) {
                    if (RhinoApp.IsRunningUnattended) return;
                } else if (RhinoApp.IsRunningBatchMode) {
                    return;
                }
                notice.ShowModal();
            }

            internal static void Modeless(Form notice) {
                if (!RhinoApp.IsRunningHeadless)
                    notice.Show();
            }

            internal static void Unrelated(Dialog notice) {
                if (!RhinoApp.IsRunningHeadless)
                    RhinoApp.WriteLine("interactive");
                notice.ShowModal();
            }
        }
        """,
        Diagnostic("TRZ2025").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"),
        Diagnostic("TRZ2025").WithLocation(1).WithArguments("Error.ShowModal", "RhinoApp.IsRunningBatchMode"));

    [Fact]
    public Task SwapsTheOneModeTestForTheUnattendedTest()
        => VerifyCodeFixAsync("""
        using Eto.Forms;
        using Rhino;

        internal static class Prompts {
            internal static void MissesBatch(Dialog notice) {
                if (RhinoApp.IsRunningHeadless) return;
                {|#0:notice.ShowModal()|};
            }

            internal static void MissesHeadless(Dialog notice) {
                if (RhinoApp.IsRunningBatchMode == false)
                    {|#1:notice.ShowModal()|};
            }
        }
        """,
        [
            Diagnostic("TRZ2025").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"),
            Diagnostic("TRZ2025").WithLocation(1).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningBatchMode"),
        ],
        """
        using Eto.Forms;
        using Rhino;

        internal static class Prompts {
            internal static void MissesBatch(Dialog notice) {
                if (RhinoApp.IsRunningUnattended) return;
                notice.ShowModal();
            }

            internal static void MissesHeadless(Dialog notice) {
                if (RhinoApp.IsRunningUnattended == false)
                    notice.ShowModal();
            }
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixWhenTwoModeTestsShareTheMember()
        => VerifyUnfixedAsync("""
        using Eto.Forms;
        using Rhino;

        internal static class Prompts {
            internal static void Logged(Dialog notice) {
                RhinoApp.WriteLine(RhinoApp.IsRunningBatchMode ? "batch" : "interactive");
                if (RhinoApp.IsRunningHeadless) return;
                {|#0:notice.ShowModal()|};
            }
        }
        """,
        Diagnostic("TRZ2025").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"));
}
