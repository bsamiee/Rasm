extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CachedInstanceTests : CSharpCodeFixVerifier<CachedInstanceRule> {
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
    public Task DropsTheReleaseOfACachedInstanceFromAUsingDeclarationOrADisposeStatement() => VerifyCodeFixAsync(
        """
        using Eto.Drawing;
        using Eto.Forms;
        using Grasshopper2.Eto.Drawing;

        internal static class Released {
            internal static float Sans() {
                using Font font = {|#0:Fonts.Sans(12f)|};
                return font.Size;
            }

            internal static float Standard() {
                using Font font = {|#1:StandardFonts.Sans(FontSize.Large, FontStyle.None)|};
                return font.Size;
            }

            internal static float Bold() {
                Font font = SystemFonts.Bold();
                float size = font.Size;
                {|#2:font|}.Dispose();
                return size;
            }

            internal static void IconsAndCursors() {
                using Icon icon = {|#3:SystemIcons.GetFileIcon("a.txt", SystemIconSize.Small)|};
                using Cursor cursor = {|#4:Cursors.Default|};
            }
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("Fonts.Sans(12f)", "Fonts.Sans"),
            Diagnostic().WithLocation(1).WithArguments("StandardFonts.Sans(FontSize.Large, FontStyle.None)", "StandardFonts.Sans"),
            Diagnostic().WithLocation(2).WithArguments("font", "SystemFonts.Bold"),
            Diagnostic().WithLocation(3).WithArguments("""SystemIcons.GetFileIcon("a.txt", SystemIconSize.Small)""", "SystemIcons.GetFileIcon"),
            Diagnostic().WithLocation(4).WithArguments("Cursors.Default", "Cursors.Default"),
        ],
        """
        using Eto.Drawing;
        using Eto.Forms;
        using Grasshopper2.Eto.Drawing;

        internal static class Released {
            internal static float Sans() {
                Font font = Fonts.Sans(12f);
                return font.Size;
            }

            internal static float Standard() {
                Font font = StandardFonts.Sans(FontSize.Large, FontStyle.None);
                return font.Size;
            }

            internal static float Bold() {
                Font font = SystemFonts.Bold();
                float size = font.Size;
                return size;
            }

            internal static void IconsAndCursors() {
                Icon icon = SystemIcons.GetFileIcon("a.txt", SystemIconSize.Small);
                Cursor cursor = Cursors.Default;
            }
        }
        """);

    [Fact]
    public Task ReportsReleasesOfCachedInstancesWithNoStatementToDrop() => VerifyUnfixedAsync(
        """
        using System;
        using Eto.Drawing;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Disposed {
            internal static void Called() => ({|#0:(IDisposable)SystemFonts.Label()|}).Dispose();

            internal static Action Grouped(Font other, bool shared) {
                Font font = shared ? SystemFonts.Bold() : other;
                return {|#1:font|}.Dispose;
            }

            internal static float Scoped() {
                using ({|#2:Brushes.Black|})
                using (Pen pen = {|#3:Pens.Black|}) return pen.Thickness;
            }

            internal static IO<Font> Used() => use({|#4:() => SystemFonts.User()|});

            internal static IO<Font> Lifted() => use({|#5:IO.lift(() => SystemFonts.User())|});

            internal static IO<SolidBrush> Pure() => use({|#6:IO.pure(Brushes.Black)|});
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("(IDisposable)SystemFonts.Label()", "SystemFonts.Label"),
        Diagnostic().WithLocation(1).WithArguments("font", "SystemFonts.Bold"),
        Diagnostic().WithLocation(2).WithArguments("Brushes.Black", "Brushes.Black"),
        Diagnostic().WithLocation(3).WithArguments("Pens.Black", "Pens.Black"),
        Diagnostic().WithLocation(4).WithArguments("() => SystemFonts.User()", "SystemFonts.User"),
        Diagnostic().WithLocation(5).WithArguments("IO.lift(() => SystemFonts.User())", "SystemFonts.User"),
        Diagnostic().WithLocation(6).WithArguments("IO.pure(Brushes.Black)", "Brushes.Black"));

    [Fact]
    public Task IgnoresReadCachedInstancesAndDisposedOwnedInstances() => VerifyAnalyzerAsync(
        """
        using Eto.Drawing;
        using Grasshopper2.Eto.Drawing;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Read {
            internal static float Created() {
                using Font font = StandardFonts.Serif(FontSize.Large, FontStyle.None);
                return font.Size;
            }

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
