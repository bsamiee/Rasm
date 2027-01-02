using Taraz.CSharp.Resources;
using Xunit;

namespace Taraz.Tests.CSharp.Resources;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SharedInstanceReleaseTests : CSharpRuleTest<SharedInstanceReleaseRule> {
    public static TheoryData<string> SharedResources
        => [
            "Fonts.Sans(12f)",
            "StandardFonts.Sans()",
            "SystemIcons.GetFileIcon(\"a.txt\", SystemIconSize.Small)",
            "Cursors.Default",
            "BrushExtensionMethods.ChequerTexture",
        ];

    [Fact]
    public Task OnlyTheChannelOpenedByTheCallerMayBeClosed() {
        static string Pixels(string source) => $$"""
        using Rhino.Render;
        using Rhino.Render.PostEffects;

        internal static class Pixels {
            internal static bool Compatible(RenderWindow window, RenderWindow.StandardChannels id, PostEffectChannel effect) {
                using RenderWindow.Channel target = window.OpenChannel(id);
                {{source}}
                return source.PixelSize() == target.PixelSize();
            }
        }
        """;

        return VerifyAsync(new() {
            TestCode = Pixels("using RenderWindow.Channel source = {|#0:effect.CPU()|};"),
            FixedCode = Pixels("RenderWindow.Channel source = effect.CPU();"),
        }, Diagnostic().WithLocation(0).WithArguments("effect.CPU()", "PostEffectChannel.CPU"));
    }

    [Fact]
    public Task RemovingASharedReleasePreservesTheLifetimeOfTheReplacementFont()
        => VerifyAsync(new() {
            TestCode = """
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
            FixedCode = """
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
        """,
        });

    [Theory]
    [MemberData(nameof(SharedResources))]
    public Task DroppingUsingPreservesAcquisitionAndTheSurroundingOwnedLifetime(string factory) {
        static string Labels(string acquisition) => $$"""
        using Eto.Drawing;
        using Eto.Forms;
        using Grasshopper2.Eto.Drawing;
        using Grasshopper2.Extensions;

        internal static class Labels {
            internal static bool Same() {
                using var owned = StandardFonts.Serif();
                {{acquisition}}
                return ReferenceEquals(shared, owned);
            }
        }
        """;

        return VerifyAsync(new() {
            TestCode = Labels($$"""using var shared = {|TNET0409:{{factory}}|};"""),
            FixedCode = Labels($"var shared = {factory};"),
        });
    }

    [Fact]
    public Task OnlyTheNarrowedWrapperIsOwnedByTheReader()
        => VerifyUnfixedAsync("""
            using System;
            using System.Reflection;

            [assembly: AssemblyMetadata("Taraz.MemberRole", "P:Buffer.Root;SharedInstance;T:Cached")]

            abstract class Cached : IDisposable { public abstract void Dispose(); }
            abstract class Wrapper : IDisposable { public abstract void Dispose(); }

            abstract class Buffer {
                public abstract IDisposable Root { get; }

                void Release(bool borrow) {
                    IDisposable value = Root;
                    using Wrapper owned = borrow ? null : value as Wrapper;
                    {|#0:value|}.Dispose();
                }
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("value", "Buffer.Root"));

    [Fact]
    public Task DeletingAMixedReleaseWouldLeakTheOwnedFont()
        => VerifyUnfixedAsync("""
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
            Diagnostic().WithLocation(0).WithArguments("font", "StandardFonts.Mono"));

    [Fact]
    public Task AReleaseCannotEraseTheAcquisitionOrAnEnclosingStatement()
        => VerifyUnfixedAsync("""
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
        => VerifyUnfixedAsync("""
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

    [Fact]
    public Task GenericResultsCanBeCopiesOrReplacements()
        => VerifyUnfixedAsync("""
            using Eto.Drawing;
            using System;
            using System.Threading.Tasks;

            internal static class Labels {
                private static T Copy<T>(T input) => input is Font font ? (T)(object)new Font(font.Family, font.Size) : input;
                private static T Replace<T>(T input, T replacement) { input = replacement; return input; }
                private static T Ignore<T>(Func<T> factory, T value) => value;
                private static T Same<T>(T input) => input;

                internal static async Task Use(bool copied) {
                    using var copy = Copy(SystemFonts.User());
                    using var replacement = Replace(SystemFonts.User(), Copy(SystemFonts.User()));
                    using var selected = Ignore(() => SystemFonts.User(), Copy(SystemFonts.User()));
                    using ({|TNET0409:Same(SystemFonts.User())|}) { }
                    using ({|TNET0409:await Task.FromResult(SystemFonts.User())|}) { }
                    using ({|TNET0409:await Task.FromResult(SystemFonts.User()).ConfigureAwait(false)|}) { }
                    using var inner = await Task.FromResult(Task.FromResult(SystemFonts.User()));
                    System.Linq.Expressions.Expression<Action> query = () => Brushes.Black.Dispose();
                    using var mixed = {|TNET0409:copied ? Copy(SystemFonts.User()) : SystemFonts.User()|};
                }
            }
            """);

    [Fact]
    public Task TheCommandRetainsItsGetter()
        => VerifyUnfixedAsync("""
            using Rhino.Input;
            using Rhino.Input.Custom;

            internal static class Commands {
                internal static void Read(GetCompletedEventArgs args) {
                    var borrowed = args.Get;
                    using ({|TNET0409:borrowed|}) { }
                    {|TNET0409:args.Get|}.Dispose();
                    using var owned = new GetObject();
                }
            }
            """);
}
