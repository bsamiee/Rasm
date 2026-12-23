using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Hosting;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnattendedDialogTests : CodeFixVerifier<HostModeRule, RhinoCodeFix, CSharpCodeFixTest<HostModeRule, RhinoCodeFix>, DefaultVerifier> {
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
        Diagnostic("TRH0106").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"),
        Diagnostic("TRH0106").WithLocation(1).WithArguments("Error.ShowModal", "RhinoApp.IsRunningBatchMode"));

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
            Diagnostic("TRH0106").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"),
            Diagnostic("TRH0106").WithLocation(1).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningBatchMode"),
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
        => new CSharpCodeFixTest<HostModeRule, RhinoCodeFix> {
            TestCode = """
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
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
            ExpectedDiagnostics = {
                Diagnostic("TRH0106").WithLocation(0).WithArguments("Dialog.ShowModal", "RhinoApp.IsRunningHeadless"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);
}
