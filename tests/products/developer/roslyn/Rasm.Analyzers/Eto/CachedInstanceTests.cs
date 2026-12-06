using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CachedInstanceTests : CSharpCodeFixVerifier<CachedInstanceAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsSystemFontsReachingADisposeUsingOrUse() => VerifyAnalyzerAsync(
        """
        using System;
        using Eto.Drawing;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Disposed {
            internal static void Called() => ({|RASM2201:(IDisposable)SystemFonts.Label()|}).Dispose();

            internal static Action Grouped(Font other, bool shared) {
                Font font = shared ? SystemFonts.Bold() : other;
                return {|RASM2201:font|}.Dispose;
            }

            internal static float Scoped() {
                using Font font = {|RASM2201:SystemFonts.Message()|};
                using ({|RASM2201:SystemFonts.Menu()|})
                using (Font shown = {|RASM2201:SystemFonts.User()|}) return font.Size + shown.Size;
            }

            internal static IO<Font> Used() => use({|RASM2201:() => SystemFonts.User()|});

            internal static IO<Font> Lifted() => use({|RASM2201:IO.lift(() => SystemFonts.User())|});
        }
        """);

    [Fact]
    public Task IgnoresReadSystemFontsAndDisposedOwnFonts() => VerifyAnalyzerAsync(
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

            internal static IO<Font> Released() => use(() => SystemFonts.Label(), static _ => unitIO);
        }
        """);
}
