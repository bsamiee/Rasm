using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Absence;

public sealed class SentinelTests : CodeFixVerifier<SentinelRule, CSharpCodeFix, CSharpCodeFixTest<SentinelRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyTheSentinelThatReachesTheStoredMemberRepresentsAbsence()
        => new CSharpCodeFixTest<SentinelRule, CSharpCodeFix> {
            TestCode = """
            using System;
            using LanguageExt;
            using Rhino;
            using Rhino.Geometry;

            internal sealed record Entry(Guid Key);

            internal sealed record NumericEntry(double Number);

            internal sealed record CountEntry(int Count);

            internal readonly record struct PresentKey(Guid Value) {
                public static implicit operator PresentKey(Guid value) => new(Guid.NewGuid());
            }

            internal sealed record ConvertedEntry(PresentKey Key);

            internal static class Entries {
                internal static Entry Empty() => {|TRZ3103:new(Guid.Empty)|};
                internal static Entry Defaulted() => {|TRZ3103:new(default)|};
                internal static Entry Replaced(Entry entry) => {|TRZ3103:entry with { Key = Guid.Empty }|};
                internal static Entry Conditional(bool present, Guid key) => {|TRZ3103:new(present ? key : Guid.Empty)|};
                internal static NumericEntry Unset() => new(RhinoMath.UnsetValue);
                internal static NumericEntry UnsetCoordinate() => new(Point3d.Unset.X);
                internal static Entry StoredBefore() {
                    Guid held = Guid.Empty;
                    Entry first = {|TRZ3103:new(held)|};
                    held = Guid.NewGuid();
                    return first;
                }
                internal static Entry Coalesced(Guid? key) => {|TRZ3103:new(key ?? Guid.Empty)|};
                internal static Entry Fallen(Option<Guid> key) => {|TRZ3103:new(key.IfNone(() => Guid.Empty))|};
                internal static CountEntry Zero() => new(default);
                internal static CountEntry EarliestYear() => new(DateTime.MinValue.Year);
                internal static NumericEntry InvalidInput() => new(double.NaN);
                internal static NumericEntry Missing(double? value) => {|TRZ3103:new(value ?? double.NaN)|};
                internal static ConvertedEntry Converted() => new(Guid.Empty);
                internal static bool Known(Entry entry) => entry.Key != Guid.Empty;
                internal static bool Measured(NumericEntry entry) => !double.IsNaN(entry.Number);
                internal static Entry Reassigned() {
                    Guid held = Guid.Empty;
                    held = Guid.NewGuid();
                    return new(held);
                }
            }
            """,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsEmptyTextOnlyForARecordMemberAnotherFileTestsForEmptiness()
        => new CSharpCodeFixTest<SentinelRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Models.cs", """
            using System;

            internal sealed partial record Entry(Guid Key, string Text);

            internal sealed record Label(string Text);

            internal sealed record Shown {
                internal Shown(Shown other, string text) {
                    other.Text = text;
                    Text = "display";
                }

                public string Text { get; set; }
                internal bool Missing => Text.Length == 0;
            }

            internal static class Flow {
                internal static Entry Blank(Guid key) => {|TRZ3103:new(key, "")|};
                internal static Label Literal() => new("");
                internal static Shown Unstored(Shown other) => new(other, "");
            }
            """),
                ("/Checks.cs", """
            internal sealed partial record Entry {
                internal bool Missing => string.IsNullOrEmpty(Text);
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AnEmptyFallbackOnlyEscapesWhenAPathReturnsItOnItsOwn()
        => VerifyAnalyzerAsync(
            """
        using System.Runtime.CompilerServices;
        using LanguageExt;

        internal static class Fallbacks {
            internal static int Coalesced(string? text) => ({|TRZ3102:text ?? ""|}).Length;
            internal static int Defaulted(Option<string> text) => {|TRZ3102:text.IfNone("")|}.Length;
            internal static int Matched(Option<string> text) => {|TRZ3102:text.Match(None: () => "", Some: value => value.Trim())|}.Length;
            internal static string Read(string key) => Lookup(key, defaultValue: "");
            internal static void Log(string label = "") { }
            internal static string Spliced(string? text) => $"[{text ?? ""}]";
            internal static string Qualified(Option<string> name, string channel) {
                string prefix = name.Match(Some: static value => value + ".", None: static () => "");
                return prefix + channel;
            }
            internal static string Concatenated(Option<string> name, string channel) {
                string prefix = name.Match(Some: static value => value + ".", None: static () => "");
                return string.Concat(prefix, channel);
            }
            internal static string Leaked(Option<string> name, string channel, bool qualify) {
                string prefix = {|TRZ3102:name.Match(Some: static value => value + ".", None: static () => "")|};
                return qualify ? prefix + channel : prefix;
            }
            internal static string Host(Option<string> text) => text.IfNone("");
            internal static int Named(string? text) => (text ?? "none").Length;
            internal static void Trace([CallerMemberName] string member = "") { }
            private static string Lookup(string key, string defaultValue) => key.Length > 0 ? key : defaultValue;
        }
        """);

    [Fact]
    public Task ReportsDefaultsDecodedAsAbsenceAndKeepsActualDefaultValues()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Defaults {
            private const int Missing = -1;
            private const uint Seed = 42;

            internal static int? Count(int {|TRZ3102:count|} = Missing) => count != Missing ? count : null;
            internal static Option<string> Name(string {|TRZ3102:label|} = "") => string.IsNullOrEmpty(label) ? Option<string>.None : Some(label);
            internal static Guid? Key(Guid {|TRZ3102:key|} = default) => key == default ? null : key;
            internal static int? Present(int {|TRZ3102:input|} = Missing) => input is not Missing ? input : null;
            internal static int? Transformed(int input = Missing) => input is not Missing ? input * 2 : null;
            internal static uint InitialSeed(uint seed = Seed) => seed;
            internal static DayOfWeek Day(DayOfWeek day = DayOfWeek.Monday) => day;
            internal static string Prefix(string prefix = "") => $"{prefix}name";
            internal static bool Empty(string label = "") => string.IsNullOrEmpty(label);
            internal static int? Reassigned(int count = Missing) {
                count = Environment.ProcessorCount;
                return count != Missing ? count : null;
            }
            internal static int? Different(int count = 0) => count != Missing ? count : null;
        }
        """);
}
