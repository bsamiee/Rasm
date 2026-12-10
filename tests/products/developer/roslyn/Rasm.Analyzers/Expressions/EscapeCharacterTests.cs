using Microsoft.CodeAnalysis.CSharp;
using Rasm.Analyzers.CodeFixes;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Expressions;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EscapeCharacterTests : CSharpCodeFixVerifier<EscapeCharacterAnalyzer, EscapeCharacterCodeFix> {

    // --- [FIXES]

    [Fact]
    public Task ReportsAndReplacesCodePointEscapeSpellingsAcrossLiteralsAndConversions() => VerifyCodeFixAsync(
        """
        using System;

        internal static class Escapes {
            internal static char LowerUnicode => '{|#0:\u001b|}';
            internal static char UpperUnicode => '{|#1:\u001B|}';
            internal static char LongUnicode => '{|#2:\U0000001B|}';
            internal static char Hex => '{|#3:\x1B|}';
            internal static char PaddedHex => '{|#4:\x001b|}';
            internal static string Ansi => "{|#5:\u001B|}[31m{|#6:\x1B|}[0m";
            internal static string LongAnsi => "{|#7:\U0000001B|}[1m";
            internal static ReadOnlySpan<byte> Utf8 => "{|#8:\u001B|}[0m"u8;
            internal static string Interpolated(int code) => $"{|#9:\u001B|}[{code}m{|#10:\x1B|}[0m";
            internal static char HexCast => {|#11:(char)0x1B|};
            internal static char DecimalCast => {|#12:(char)27|};
            internal static char Converted => {|#13:Convert.ToChar(27)|};
            internal static string Utf32 => {|#14:char.ConvertFromUtf32(27)|};
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments(@"\u001b"),
            Diagnostic().WithLocation(1).WithArguments(@"\u001B"),
            Diagnostic().WithLocation(2).WithArguments(@"\U0000001B"),
            Diagnostic().WithLocation(3).WithArguments(@"\x1B"),
            Diagnostic().WithLocation(4).WithArguments(@"\x001b"),
            Diagnostic().WithLocation(5).WithArguments(@"\u001B"),
            Diagnostic().WithLocation(6).WithArguments(@"\x1B"),
            Diagnostic().WithLocation(7).WithArguments(@"\U0000001B"),
            Diagnostic().WithLocation(8).WithArguments(@"\u001B"),
            Diagnostic().WithLocation(9).WithArguments(@"\u001B"),
            Diagnostic().WithLocation(10).WithArguments(@"\x1B"),
            Diagnostic().WithLocation(11).WithArguments("(char)0x1B"),
            Diagnostic().WithLocation(12).WithArguments("(char)27"),
            Diagnostic().WithLocation(13).WithArguments("Convert.ToChar(27)"),
            Diagnostic().WithLocation(14).WithArguments("char.ConvertFromUtf32(27)"),
        ],
        """
        using System;

        internal static class Escapes {
            internal static char LowerUnicode => '\e';
            internal static char UpperUnicode => '\e';
            internal static char LongUnicode => '\e';
            internal static char Hex => '\e';
            internal static char PaddedHex => '\e';
            internal static string Ansi => "\e[31m\e[0m";
            internal static string LongAnsi => "\e[1m";
            internal static ReadOnlySpan<byte> Utf8 => "\e[0m"u8;
            internal static string Interpolated(int code) => $"\e[{code}m\e[0m";
            internal static char HexCast => '\e';
            internal static char DecimalCast => '\e';
            internal static char Converted => '\e';
            internal static string Utf32 => "\e";
        }
        """);

    // --- [EXEMPTIONS]

    [Fact]
    public Task IgnoresEscapeShorthandEscapedBackslashesVerbatimRawOtherCodePointsAndVariables() => VerifyAnalyzerAsync(
        """"
        using System;

        internal static class Kept {
            internal static char Shorthand => '\e';
            internal static string Ansi => "\e[0m";
            internal static ReadOnlySpan<byte> Utf8 => "\e[0m"u8;
            internal static string Interpolated(int code) => $"\e[{code}m";
            internal static string EscapedBackslash => "\\u001B\\x1B\\U0000001B";
            internal static string Verbatim => @"\u001B\x1B";
            internal static string VerbatimInterpolated(int code) => $@"\u001B{code}";
            internal static string Raw => """\u001B\x1B""";
            internal static char Adjacent => '\u001A';
            internal static char Next => '\u001C';
            internal static char OtherCast => (char)26;
            internal static char OtherConvert => Convert.ToChar(65);
            internal static string OtherUtf32 => char.ConvertFromUtf32(65);
            internal static char DynamicCast(int code) => (char)code;
            internal static char DynamicConvert(int code) => Convert.ToChar(code);
            internal static string DynamicUtf32(int code) => char.ConvertFromUtf32(code);
        }
        """");

    [Fact]
    public Task StaysSilentBelowCSharp13() => VerifyAsync(new() {
        LanguageVersion = LanguageVersion.CSharp12,
        TestCode = """
            using System;

            internal static class OlderLanguage {
                internal static char Unicode => '\u001B';
                internal static string Hex => "\x1B[0m";
                internal static char Cast => (char)0x1B;
                internal static char Converted => Convert.ToChar(27);
                internal static string Utf32 => char.ConvertFromUtf32(27);
            }
            """,
    });
}
