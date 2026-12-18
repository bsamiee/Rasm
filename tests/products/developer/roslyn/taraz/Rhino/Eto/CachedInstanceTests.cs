using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino.Eto;
using Xunit;

namespace Taraz.Tests.Rhino.Eto;

public sealed class CachedInstanceTests : CodeFixVerifier<CachedInstanceRule, RhinoCodeFix, CSharpCodeFixTest<CachedInstanceRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyTheChannelOpenedByTheCallerMayBeClosed()
        => VerifyCodeFixAsync("""
        using Rhino.Render;
        using Rhino.Render.PostEffects;

        internal static class Pixels {
            internal static bool Compatible(RenderWindow window, RenderWindow.StandardChannels id, PostEffectChannel effect) {
                using RenderWindow.Channel target = window.OpenChannel(id);
                using RenderWindow.Channel source = {|#0:effect.CPU()|};
                return source.PixelSize() == target.PixelSize();
            }
        }
        """,
        [Diagnostic().WithLocation(0).WithArguments("effect.CPU()", "PostEffectChannel.CPU")],
        """
        using Rhino.Render;
        using Rhino.Render.PostEffects;

        internal static class Pixels {
            internal static bool Compatible(RenderWindow window, RenderWindow.StandardChannels id, PostEffectChannel effect) {
                using RenderWindow.Channel target = window.OpenChannel(id);
                RenderWindow.Channel source = effect.CPU();
                return source.PixelSize() == target.PixelSize();
            }
        }
        """);

    [Fact]
    public Task RemovingASharedReleasePreservesTheLifetimeOfTheReplacementFont()
        => VerifyCodeFixAsync("""
        using Eto.Drawing;

        internal static class Labels {
            internal static float Size() {
                Font font = SystemFonts.Bold();
                Font original = font;
                font = new Font(original.Family, original.Size);
                float size = font.Size;
                {|TRZ2201:original|}.Dispose();
                font.Dispose();
                return size;
            }
        }
        """,
        """
        using Eto.Drawing;

        internal static class Labels {
            internal static float Size() {
                Font font = SystemFonts.Bold();
                Font original = font;
                font = new Font(original.Family, original.Size);
                float size = font.Size;
                font.Dispose();
                return size;
            }
        }
        """);

    public static TheoryData<string> SharedResources
        => [
            "Fonts.Sans(12f)",
            "StandardFonts.Sans()",
            "SystemIcons.GetFileIcon(\"a.txt\", SystemIconSize.Small)",
            "Cursors.Default",
            "BrushExtensionMethods.ChequerTexture",
        ];

    [Theory]
    [MemberData(nameof(SharedResources))]
    public Task DroppingUsingPreservesAcquisitionAndTheSurroundingOwnedLifetime(string factory)
        => VerifyCodeFixAsync($$"""
        using Eto.Drawing;
        using Eto.Forms;
        using Grasshopper2.Eto.Drawing;
        using Grasshopper2.Extensions;

        internal static class Labels {
            internal static bool Same() {
                using var owned = StandardFonts.Serif();
                using var shared = {|TRZ2201:{{factory}}|};
                return ReferenceEquals(shared, owned);
            }
        }
        """,
        $$"""
        using Eto.Drawing;
        using Eto.Forms;
        using Grasshopper2.Eto.Drawing;
        using Grasshopper2.Extensions;

        internal static class Labels {
            internal static bool Same() {
                using var owned = StandardFonts.Serif();
                var shared = {{factory}};
                return ReferenceEquals(shared, owned);
            }
        }
        """);

    [Fact]
    public Task DeletingAMixedReleaseWouldLeakTheOwnedFont()
        => new CSharpCodeFixTest<CachedInstanceRule, RhinoCodeFix> {
            TestCode = """
        using Eto.Drawing;
        using Grasshopper2.Eto.Drawing;

        internal static class Labels {
            internal static float Size(bool shared) {
                Font font = shared
                    ? StandardFonts.Mono(FontSize.Large, FontStyle.None)
                    : StandardFonts.Script(FontSize.Large, FontStyle.None);
                float size = font.Size;
                {|#0:font|}.Dispose();
                return size;
            }
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
            ExpectedDiagnostics = {
            Diagnostic().WithLocation(0).WithArguments("font", "StandardFonts.Mono"),
        },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AReleaseCannotEraseTheAcquisitionOrAnEnclosingStatement()
        => new CSharpCodeFixTest<CachedInstanceRule, RhinoCodeFix> {
            TestCode = """
        using System;
        using Eto.Drawing;

        internal static class Disposed {
            internal static void Called() => ({|TRZ2201:(IDisposable)SystemFonts.Label()|}).Dispose();

            internal static Action Grouped(Font other, bool shared) {
                Font font = shared ? SystemFonts.Bold() : other;
                return {|TRZ2201:font|}.Dispose;
            }

            internal static float Scoped() {
                using ({|TRZ2201:Brushes.Black|})
                using (Pen pen = {|TRZ2201:Pens.Black|}) return pen.Thickness;
            }
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task OnlyAnOwningEffectReleasesItsCachedResult()
        => new CSharpCodeFixTest<CachedInstanceRule, RhinoCodeFix> {
            TestCode = """
        using Eto.Drawing;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Disposed {
            internal static IO<Font> Used() => use({|TRZ2201:() => SystemFonts.User()|});
            internal static IO<Font> Lifted() => use({|TRZ2201:IO.lift(() => SystemFonts.User())|});
            internal static IO<SolidBrush> Pure() => use({|TRZ2201:IO.pure(Brushes.Black)|});
            internal static IO<float> Measured() => IO.lift(() => SystemFonts.Label()).Map(static font => font.Size);
            internal static IO<Font> Kept() => use(() => SystemFonts.Label(), static _ => unitIO);
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);
}
