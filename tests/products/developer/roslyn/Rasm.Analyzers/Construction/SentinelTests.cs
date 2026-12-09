using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Construction;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SentinelTests : CSharpCodeFixVerifier<SentinelAnalyzer, EmptyCodeFixProvider> {

    // --- [EXPECTED]

    private static readonly DiagnosticResult s_reported = new("RASM3102", DiagnosticSeverity.Error);

    // --- [RECORDS]

    [Fact]
    public Task ReportsRecordValueThatCanBeASentinelButNotAPresentOrOverwrittenValue() => new CSharpCodeFixTest<SentinelAnalyzer, EmptyCodeFixProvider> {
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
                internal static NumericEntry Unset() => {|#4:new(RhinoMath.UnsetValue)|};
                internal static NumericEntry UnsetCoordinate() => {|#5:new(Point3d.Unset.X)|};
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
                internal static NumericEntry Ordinary() => new(Unsettled);
                internal static ConvertedEntry Converted() => new(Guid.Empty);
                internal static Entry Reassigned() {
                    Guid held = Guid.Empty;
                    held = Guid.NewGuid();
                    return new(held);
                }
            }
            """,
        TestState = { AnalyzerConfigFiles = { ("/.globalconfig", """
            is_global = true
            RASM3102.sentinels = RhinoCommon:Unset
            """), }, },
        ExpectedDiagnostics = {
            s_reported.WithLocation(0).WithArguments("Entry", "Guid.Empty"),
            s_reported.WithLocation(1).WithArguments("Entry", "default"),
            s_reported.WithLocation(2).WithArguments("Entry", "Guid.Empty"),
            s_reported.WithLocation(3).WithArguments("Entry", "Guid.Empty"),
            s_reported.WithLocation(4).WithArguments("NumericEntry", "RhinoMath.UnsetValue"),
            s_reported.WithLocation(5).WithArguments("NumericEntry", "Point3d.Unset"),
            s_reported.WithLocation(6).WithArguments("Entry", "Guid.Empty"),
            s_reported.WithLocation(7).WithArguments("Entry", "Guid.Empty"),
            s_reported.WithLocation(8).WithArguments("Entry", "Guid.Empty"),
        },
    }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsEmptyTextOnlyForARecordMemberAnotherFileTestsForEmptiness() => new CSharpCodeFixTest<SentinelAnalyzer, EmptyCodeFixProvider> {
        TestState = { Sources = {
            ("/Models.cs", """
            using System;

            internal sealed partial record Entry(Guid Key, string Text);

            internal sealed record Label(string Text);

            internal sealed record Shown(string {|CS8907:Text|}) {
                public string Text { get; init; } = "display";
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
        ExpectedDiagnostics = { s_reported.WithLocation(0).WithArguments("Entry", "\"\"") },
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
            internal static string Read(string key) => Lookup(key, {|#3:defaultValue: ""|});
            internal static void Log(string {|#4:label|} = "") { }
            internal static string Spliced(string? text) => $"[{text ?? ""}]";
            internal static string Host(Option<string> text) => text.IfNone("");
            internal static int Named(string? text) => (text ?? "none").Length;
            internal static void Trace([CallerMemberName] string member = "") { }
            private static string Lookup(string key, string defaultValue) => key.Length > 0 ? key : defaultValue;
        }
        """,
        s_reported.WithLocation(0).WithArguments("text ?? \"\"", "\"\""),
        s_reported.WithLocation(1).WithArguments("""text.IfNone("")""", "\"\""),
        s_reported.WithLocation(2).WithArguments("""text.Match(None: () => "", Some: value => value.Trim())""", "() => \"\""),
        s_reported.WithLocation(3).WithArguments("Lookup", "\"\""),
        s_reported.WithLocation(4).WithArguments("Log", "\"\""));
}
