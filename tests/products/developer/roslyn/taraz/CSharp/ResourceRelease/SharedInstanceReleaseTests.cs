using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.CSharp.Resources;
using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests.CSharp.ResourceRelease;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SharedInstanceReleaseTests : CSharpRuleTest<SharedInstanceReleaseRule> {
    private static readonly (string Path, string Content) s_rhinoRoles = MetadataReferences.Table(typeof(RhinoCodeFix).Assembly, "MemberRoles.Rhino.txt");

    [Fact]
    public Task OnlyTheChannelOpenedByTheCallerMayBeClosed()
        => VerifyReleaseAsync("""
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
        """,
        Diagnostic().WithLocation(0).WithArguments("effect.CPU()", "PostEffectChannel.CPU"));

    [Fact]
    public Task RemovingASharedReleasePreservesTheLifetimeOfTheReplacementFont()
        => VerifyReleaseAsync("""
        using Eto.Drawing;

        internal static class Labels {
            internal static float Size() {
                Font font = SystemFonts.Bold();
                Font original = font;
                font = new Font(original.Family, original.Size);
                float size = font.Size;
                {|TNET0409:original|}.Dispose();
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
        => VerifyReleaseAsync($$"""
        using Eto.Drawing;
        using Eto.Forms;
        using Grasshopper2.Eto.Drawing;
        using Grasshopper2.Extensions;

        internal static class Labels {
            internal static bool Same() {
                using var owned = StandardFonts.Serif();
                using var shared = {|TNET0409:{{factory}}|};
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
        => VerifyReleaseAsync("""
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
            fixedSource: null, Diagnostic().WithLocation(0).WithArguments("font", "StandardFonts.Mono"));

    [Fact]
    public Task AReleaseCannotEraseTheAcquisitionOrAnEnclosingStatement()
        => VerifyReleaseAsync("""
            using System;
            using Eto.Drawing;

            internal static class Disposed {
                internal static void Called() => ({|TNET0409:(IDisposable)SystemFonts.Label()|}).Dispose();

                internal static Action Grouped(Font other, bool shared) {
                    Font font = shared ? SystemFonts.Bold() : other;
                    return {|TNET0409:font|}.Dispose;
                }

                internal static float Scoped() {
                    using ({|TNET0409:Brushes.Black|})
                    using (Pen pen = {|TNET0409:Pens.Black|}) return pen.Thickness;
                }
            }
            """);

    [Fact]
    public Task OnlyAnOwningEffectReleasesItsCachedResult()
        => VerifyReleaseAsync("""
            using Eto.Drawing;
            using LanguageExt;
            using static LanguageExt.Prelude;

            internal static class Disposed {
                internal static IO<Font> Used() => use({|TNET0409:() => SystemFonts.User()|});
                internal static IO<Font> Lifted() => use({|TNET0409:IO.lift(() => SystemFonts.User())|});
                internal static IO<SolidBrush> Pure() => use({|TNET0409:IO.pure(Brushes.Black)|});
                internal static IO<float> Measured() => IO.lift(() => SystemFonts.Label()).Map(static font => font.Size);
                internal static IO<Font> Kept() => use(() => SystemFonts.Label(), static _ => unitIO);
            }
            """);

    private static Task VerifyReleaseAsync(string source, string? fixedSource = null, params DiagnosticResult[] expected) {
        CSharpCodeFixTest<SharedInstanceReleaseRule, CSharpCodeFix> test = new() { TestCode = source, TestState = { AdditionalFiles = { s_rhinoRoles } } };
        if (fixedSource is null) test.FixedState.InheritanceMode = StateInheritanceMode.AutoInheritAll;
        else test.FixedCode = fixedSource;
        test.ExpectedDiagnostics.AddRange(expected);
        return test.RunAsync(TestContext.Current.CancellationToken);
    }
}
