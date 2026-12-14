using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SentinelTests : CSharpAnalyzerVerifier<SentinelRule> {

    // --- [EXPECTED]

    private static readonly DiagnosticResult s_reported = new("TRZ3102", DiagnosticSeverity.Error);

    private static readonly DiagnosticResult s_recorded = new("TRZ3103", DiagnosticSeverity.Error);

    // --- [RECORDS]

    [Fact]
    public Task ReportsRecordValueThatCanBeASentinelButNotAPresentOrOverwrittenValue() => new CSharpAnalyzerTest<SentinelRule> {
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
                private const double Unsettled = 3d;
                internal static Entry Empty() => {|#0:new(Guid.Empty)|};
                internal static Entry Defaulted() => {|#1:new(default)|};
                internal static Entry Replaced(Entry entry) => {|#2:entry with { Key = Guid.Empty }|};
                internal static Entry Conditional(bool present, Guid key) => {|#3:new(present ? key : Guid.Empty)|};
                internal static NumericEntry Unset() => new(RhinoMath.UnsetValue);
                internal static NumericEntry UnsetCoordinate() => new(Point3d.Unset.X);
                internal static Entry StoredBefore() {
                    Guid held = Guid.Empty;
                    Entry first = {|#6:new(held)|};
                    held = Guid.NewGuid();
                    return first;
                }
                internal static Entry Coalesced(Guid? key) => {|#7:new(key ?? Guid.Empty)|};
                internal static Entry Fallen(Option<Guid> key) => {|#8:new(key.IfNone(() => Guid.Empty))|};
                internal static Entry Present(Guid key) => new(key);
                internal static CountEntry Zero() => new(default);
                internal static CountEntry EarliestYear() => new(DateTime.MinValue.Year);
                internal static NumericEntry Ordinary() => new(Unsettled);
                internal static NumericEntry InvalidInput() => new(double.NaN);
                internal static NumericEntry Missing(double? value) => {|#4:new(value ?? double.NaN)|};
                internal static ConvertedEntry Converted() => new(Guid.Empty);
                internal static Entry Reassigned() {
                    Guid held = Guid.Empty;
                    held = Guid.NewGuid();
                    return new(held);
                }
            }
            """,
        ExpectedDiagnostics = {
            s_recorded.WithLocation(0).WithArguments("Entry", "Guid.Empty"),
            s_recorded.WithLocation(1).WithArguments("Entry", "default"),
            s_recorded.WithLocation(2).WithArguments("Entry", "Guid.Empty"),
            s_recorded.WithLocation(3).WithArguments("Entry", "Guid.Empty"),
            s_recorded.WithLocation(4).WithArguments("NumericEntry", "double.NaN"),
            s_recorded.WithLocation(6).WithArguments("Entry", "Guid.Empty"),
            s_recorded.WithLocation(7).WithArguments("Entry", "Guid.Empty"),
            s_recorded.WithLocation(8).WithArguments("Entry", "Guid.Empty"),
        },
    }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsEmptyTextOnlyForARecordMemberAnotherFileTestsForEmptiness() => new CSharpAnalyzerTest<SentinelRule> {
        TestState = { Sources = {
            ("/Models.cs", """
            using System;

            internal sealed partial record Entry(Guid Key, string Text);

            internal sealed record Label(string Text);

            internal sealed record Shown {
                internal Shown(string text) => Text = "display";

                public string Text { get; init; }
                internal bool Missing => Text.Length == 0;
            }

            internal static class Flow {
                internal static Entry Blank(Guid key) => {|#0:new(key, "")|};
                internal static Label Literal() => new("");
                internal static Shown Unstored() => new("");
            }
            """),
            ("/Checks.cs", """
            internal sealed partial record Entry {
                internal bool Missing => string.IsNullOrEmpty(Text);
            }
            """),
        }, },
        ExpectedDiagnostics = { s_recorded.WithLocation(0).WithArguments("Entry", "\"\"") },
    }.RunAsync(TestContext.Current.CancellationToken);

    // --- [FALLBACKS]

    [Fact]
    public Task ReportsEmptyStringFallbackButNotOneSplicedIntoTextConvertedForAHostOrFilledByTheCaller() => VerifyAnalyzerAsync(
        """
        using System.Runtime.CompilerServices;
        using LanguageExt;

        internal static class Fallbacks {
            internal static int Coalesced(string? text) => ({|#0:text ?? ""|}).Length;
            internal static int Defaulted(Option<string> text) => {|#1:text.IfNone("")|}.Length;
            internal static int Matched(Option<string> text) => {|#2:text.Match(None: () => "", Some: value => value.Trim())|}.Length;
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
                string prefix = {|#3:name.Match(Some: static value => value + ".", None: static () => "")|};
                return qualify ? prefix + channel : prefix;
            }
            internal static string Host(Option<string> text) => text.IfNone("");
            internal static int Named(string? text) => (text ?? "none").Length;
            internal static void Trace([CallerMemberName] string member = "") { }
            private static string Lookup(string key, string defaultValue) => key.Length > 0 ? key : defaultValue;
        }
        """,
        s_reported.WithLocation(0).WithArguments("text ?? \"\"", "\"\""),
        s_reported.WithLocation(1).WithArguments("""text.IfNone("")""", "\"\""),
        s_reported.WithLocation(2).WithArguments("""text.Match(None: () => "", Some: value => value.Trim())""", "() => \"\""),
        s_reported.WithLocation(3).WithArguments("""name.Match(Some: static value => value + ".", None: static () => "")""", "static () => \"\""));

    [Fact]
    public Task ReportsDefaultsDecodedAsAbsenceAndKeepsActualDefaultValues() => VerifyAnalyzerAsync(
        """
        using System;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Defaults {
            private const int Missing = -1;
            private const uint Seed = 42;

            internal static int? Count(int {|#0:count|} = Missing) => count != Missing ? count : null;
            internal static Option<string> Name(string {|#1:label|} = "") => string.IsNullOrEmpty(label) ? Option<string>.None : Some(label);
            internal static Guid? Key(Guid {|#2:key|} = default) => key == default ? null : key;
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
        """,
        s_reported.WithLocation(0).WithArguments("Count", "Missing"),
        s_reported.WithLocation(1).WithArguments("Name", "\"\""),
        s_reported.WithLocation(2).WithArguments("Key", "default"));
}
