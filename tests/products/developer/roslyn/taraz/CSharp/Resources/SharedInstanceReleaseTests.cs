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
            using LanguageExt;
            using static LanguageExt.Prelude;

            [assembly: AssemblyMetadata("Taraz.MemberRole", "P:Buffer.Root;SharedInstance;T:Cached")]
            [assembly: AssemblyMetadata("Taraz.MemberRole", "P:Buffer.Shared;SharedInstance")]

            abstract class Cached : IDisposable { public abstract void Dispose(); }
            abstract class Wrapper : IDisposable { public abstract void Dispose(); }

            abstract class Buffer {
                public abstract IDisposable Root { get; }
                public abstract IDisposable Shared { get; }

                void Release(bool borrow) {
                    IDisposable value = Root;
                    using Wrapper? owned = borrow ? null : value as Wrapper;
                    using IDisposable direct = (Wrapper)Root;
                    using IDisposable? cast = borrow ? null : value as Wrapper;
                    ((IDisposable)(Wrapper)Root).Dispose();
                    Wrapper? narrowed = value as Wrapper;
                    IDisposable? widened = narrowed;
                    widened?.Dispose();
                    if (value is Wrapper matched) {
                        IDisposable asInterface = matched;
                        asInterface.Dispose();
                    }

                    {|#0:value|}.Dispose();
                    using IDisposable mixed = {|#1:borrow ? (Wrapper)Root : Root|};
                    using IDisposable cached = {|#2:(Cached)Root|};
                    IDisposable mixedShared = borrow ? (Wrapper)Root : Shared;
                    {|#3:mixedShared|}.Dispose();
                }

                IO<Wrapper> Acquired() => use(() => (Wrapper)Root);
                IO<Wrapper> Lifted() => use(IO.lift(() => (Wrapper)Root));
                IO<Wrapper> Pure() => use(IO.pure((Wrapper)Root));
                IO<IDisposable> WidenedInEffect() => use(() => (IDisposable)(Wrapper)Root);
                IO<Wrapper> Maybe() => useMaybe(IO.pure((Wrapper)Root)).As();
                IO<IDisposable> Unnarrowed() => use({|#4:() => Root|});
                IO<Cached> SharedNarrowing() => use({|#5:() => (Cached)Root|});
                IO<IDisposable> UnnarrowedLift() => use({|#6:IO.lift(() => Root)|});
                IO<IDisposable> UnnarrowedPure() => use({|#7:IO.pure(Root)|});
                IO<IDisposable> MixedEffect(bool borrow) => use({|#8:() => borrow ? (Wrapper)Root : Root|});
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("value", "Buffer.Root"),
            Diagnostic().WithLocation(1).WithArguments("borrow ? (Wrapper)Root : Root", "Buffer.Root"),
            Diagnostic().WithLocation(2).WithArguments("(Cached)Root", "Buffer.Root"),
            Diagnostic().WithLocation(3).WithArguments("mixedShared", "Buffer.Shared"),
            Diagnostic().WithLocation(4).WithArguments("() => Root", "Buffer.Root"),
            Diagnostic().WithLocation(5).WithArguments("() => (Cached)Root", "Buffer.Root"),
            Diagnostic().WithLocation(6).WithArguments("IO.lift(() => Root)", "Buffer.Root"),
            Diagnostic().WithLocation(7).WithArguments("IO.pure(Root)", "Buffer.Root"),
            Diagnostic().WithLocation(8).WithArguments("() => borrow ? (Wrapper)Root : Root", "Buffer.Root"));

    [Fact]
    public Task QualifiedSharedTypeRowExpandsDisposableMembers()
        => VerifyUnfixedAsync("""
            using System;
            using System.Reflection;
            using LanguageExt;
            using static LanguageExt.Prelude;

            [assembly: AssemblyMetadata("Taraz.MemberRole", "T:Factory;SharedInstance;T:Cached")]

            abstract class Cached : IDisposable { public abstract void Dispose(); }
            abstract class Wrapper : IDisposable { public abstract void Dispose(); }

            abstract class Factory {
                public abstract IDisposable Root { get; }
                public abstract IDisposable Open();
                public abstract Wrapper Owned();
                public abstract T Create<T>() where T : IDisposable;

                void Release() {
                    using IDisposable root = {|#0:Root|};
                    using IDisposable opened = {|#1:Open()|};
                    using IDisposable created = {|#2:Create<IDisposable>()|};
                    using Wrapper narrowed = (Wrapper)Open();
                    using IDisposable widened = (Wrapper)Open();
                    using Wrapper owned = Owned();
                    using IDisposable widenedOwned = Owned();
                    using IDisposable genericWrapper = Create<Wrapper>();
                }

                IO<IDisposable> Acquired() => use({|#3:() => Open()|});
                IO<IDisposable> Delegate() => use({|#4:Open|});
                IO<IDisposable> GenericDelegate() => use({|#5:Create<IDisposable>|});
                IO<Wrapper> Narrowed() => use(() => (Wrapper)Open());
                IO<Wrapper> OwnedDelegate() => use(Owned);
                IO<Wrapper> GenericWrapperDelegate() => use(Create<Wrapper>);
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("Root", "Factory.Root"),
            Diagnostic().WithLocation(1).WithArguments("Open()", "Factory.Open"),
            Diagnostic().WithLocation(2).WithArguments("Create<IDisposable>()", "Factory.Create"),
            Diagnostic().WithLocation(3).WithArguments("() => Open()", "Factory.Open"),
            Diagnostic().WithLocation(4).WithArguments("Open", "Factory.Open"),
            Diagnostic().WithLocation(5).WithArguments("Create<IDisposable>", "Factory.Create"));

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
