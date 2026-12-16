extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class UnattendedDialogTests : CSharpCodeFixVerifier<HostModeRule> {
    [Fact]
    public Task RequiresBothUnattendedModesOnEveryPathToAModalCall()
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
        }
        """,
        Diagnostic("TRZ2025").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"),
        Diagnostic("TRZ2025").WithLocation(1).WithArguments("Error.ShowModal", "RhinoApp.IsRunningBatchMode"));

    [Fact]
    public Task FixesBothGuardPolaritiesWithoutChangingWhenTheDialogOpensInteractively()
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
    public Task ChangingAGuardCannotSuppressUnrelatedWorkInBatchMode()
        => VerifyUnfixedAsync("""
        using Eto.Forms;
        using Rhino;

        internal static class Prompts {
            internal static void Logged(Dialog notice) {
                if (RhinoApp.IsRunningHeadless) return;
                RhinoApp.WriteLine("window ready");
                {|#0:notice.ShowModal()|};
            }
        }
        """,
        Diagnostic("TRZ2025").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"));
}
