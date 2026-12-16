extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

public sealed class RejectedDeclarationTests : CSharpAnalyzerVerifier<RejectedDeclarationRule> {
    [Fact]
    public Task ReplacingTheSandboxDelegateDropsPreviouslyRegisteredListeners()
        => VerifyAnalyzerAsync("""
        using System;
        using Grasshopper2;

        internal static class Listeners {
            internal static void Attach(EventHandler first, EventHandler second) {
                Settings.SandBoxChanged += first;
                {|TRZ2309:Settings.SandBoxChanged|} = second;
                Settings.SandBoxChanged -= second;
            }
        }
        """);

    public static TheoryData<string> RefusedConversions => new() {
        "int {|TRZ2309:Count|}(string text) => text.Length",
        "void {|TRZ2309:Count|}<T>(T text, out int count) => count = 0",
        "void {|TRZ2309:Count|}(string text, ref int count) => count = text.Length",
        "void {|TRZ2309:Count|}(string text, out string copy) => copy = text",
    };

    [Theory]
    [MemberData(nameof(RefusedConversions))]
    public Task AConversionMustBindOneInputAndOneDifferentConcreteOutput(string declaration)
        => VerifyAnalyzerAsync($$"""
        using Grasshopper2.Types.Conversion;

        public static class Conversions {
            [Merit(Merit.Fair)]
            public static {{declaration}};

            [Merit(Merit.Fair)]
            public static void Length(string text, out int count) => count = text.Length;
        }
        """);

    [Fact]
    public Task ZeroMeritPreventsRegistrationEvenWhenTheSignatureFits()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Types.Conversion;

        public static class Conversions {
            [Merit(Merit.Zilch)]
            public static void {|TRZ2309:Count|}(string text, out int count) => count = text.Length;

            [Merit(Merit.Fair)]
            public static void Length(string text, out int count) => count = text.Length;
        }
        """);

    [Fact]
    public Task ConversionErrorsHaveTwoFormatArgumentsAndCanEscapeBraces()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Types.Conversion;

        internal static class Messages {
            internal static void Format(string supplied) {
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), {|TRZ2309:"{0} to {2}"|});
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), {|TRZ2309:"{1"|});
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), "{{2}} {0} to {1}");
                _ = ConversionRepository.CustomError(typeof(string), typeof(int), supplied);
            }
        }
        """);

    [Fact]
    public Task SettingsNeedANamedFileEntryOfAReadableType()
        => VerifyAnalyzerAsync("""
        using Grasshopper2;

        internal static class Preferences {
            internal static void Register(SettingsFile file) {
                _ = new Settings.Setting<int>({|TRZ2309:" "|}, file, 1);
                _ = new Settings.Setting<int>("Rows", {|TRZ2309:null|}, 1);
                _ = {|TRZ2309:new Settings.Setting<decimal>("Amount", file, 1m)|};
                _ = new Settings.Setting<double>("Amount", file, 1d);
            }
        }
        """);

    [Fact]
    public Task TheSameInputCannotBeRegisteredTwiceUnderDifferentPositions()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Parameters;

        internal static class Inputs {
            internal static void Declare(InputAdder inputs, IParameter first, IParameter second) {
                inputs.Add(first);
                inputs.Add(second);
                inputs.Add({|TRZ2309:second|});
            }
        }
        """);

    [Fact]
    public Task AConversionRegistrationNeedsAnActualMethod()
        => VerifyAnalyzerAsync("""
        using System.Reflection;
        using Grasshopper2.Types.Conversion;

        internal static class Conversions {
            internal static bool Register(MethodInfo method)
                => ConversionServer.TryAddConversion(method) || ConversionServer.TryAddConversion({|TRZ2309:null|});
        }
        """);
}
