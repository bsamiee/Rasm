using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CachedInstanceTests : CSharpAnalyzerVerifier<CachedInstanceAnalyzer> {
    [Fact]
    public Task DoesNotTreatLocalsInsideTheAcquisitionCallbackAsOwnedResources() => VerifyAnalyzerAsync(
        """
        using System;
        using Eto.Drawing;

        internal static class Labels {
            internal static float Measure() {
                using Font owned = Create(() => {
                    Font borrowed = SystemFonts.Label();
                    return new Font(borrowed.Family, borrowed.Size);
                });
                return owned.Size;
            }

            private static Font Create(Func<Font> acquire) => acquire();
        }
        """);

    [Fact]
    public Task ReportsAllSixCachedEtoOwnersReachingDisposeUsingUseLiftOrPure() => VerifyAnalyzerAsync(
        """
        using System;
        using Eto.Drawing;
        using Eto.Forms;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Disposed {
            internal static void Called() => ({|#0:(IDisposable)SystemFonts.Label()|}).Dispose();

            internal static Action Grouped(Font other, bool shared) {
                Font font = shared ? SystemFonts.Bold() : other;
                return {|#1:font|}.Dispose;
            }

            internal static float Scoped() {
                using Font font = {|#2:Fonts.Sans(12f)|};
                using ({|#3:Brushes.Black|})
                using (Pen pen = {|#4:Pens.Black|}) return font.Size + pen.Thickness;
            }

            internal static void IconsAndCursors() {
                using Icon icon = {|#5:SystemIcons.GetFileIcon("a.txt", SystemIconSize.Small)|};
                using Cursor cursor = {|#6:Cursors.Default|};
            }

            internal static IO<Font> Used() => use({|#7:() => SystemFonts.User()|});

            internal static IO<Font> Lifted() => use({|#8:IO.lift(() => SystemFonts.User())|});

            internal static IO<SolidBrush> Pure() => use({|#9:IO.pure(Brushes.Black)|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("(IDisposable)SystemFonts.Label()", "SystemFonts.Label"),
        Diagnostic().WithLocation(1).WithArguments("font", "SystemFonts.Bold"),
        Diagnostic().WithLocation(2).WithArguments("Fonts.Sans(12f)", "Fonts.Sans"),
        Diagnostic().WithLocation(3).WithArguments("Brushes.Black", "Brushes.Black"),
        Diagnostic().WithLocation(4).WithArguments("Pens.Black", "Pens.Black"),
        Diagnostic().WithLocation(5).WithArguments("""SystemIcons.GetFileIcon("a.txt", SystemIconSize.Small)""", "SystemIcons.GetFileIcon"),
        Diagnostic().WithLocation(6).WithArguments("Cursors.Default", "Cursors.Default"),
        Diagnostic().WithLocation(7).WithArguments("() => SystemFonts.User()", "SystemFonts.User"),
        Diagnostic().WithLocation(8).WithArguments("IO.lift(() => SystemFonts.User())", "SystemFonts.User"),
        Diagnostic().WithLocation(9).WithArguments("IO.pure(Brushes.Black)", "Brushes.Black"));

    [Fact]
    public Task IgnoresReadCachedInstancesAndDisposedOwnedInstances() => VerifyAnalyzerAsync(
        """
        using Eto.Drawing;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Read {
            internal static IO<float> Measured() => IO.lift(() => SystemFonts.Label()).Map(static font => font.Size);

            internal static float Owned() {
                Font font = SystemFonts.Label();
                float size = font.Size;
                font = new Font(SystemFont.Label);
                font.Dispose();
                return size;
            }

            internal static void OwnBrush() {
                using SolidBrush brush = new(Colors.Black);
            }

            internal static IO<Font> Released() => use(() => SystemFonts.Label(), static _ => unitIO);
        }
        """);
}
