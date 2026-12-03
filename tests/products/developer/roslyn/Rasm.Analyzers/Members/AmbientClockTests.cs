using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AmbientClockTests : CSharpCodeFixVerifier<AmbientClockAnalyzer, EmptyCodeFixProvider> {

    // --- [RASM3106]

    [Fact]
    public Task ReportsAmbientClockReadsByMemberOrTypeAndIgnoresReadsOfAnInjectedClock() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Diagnostics;
        using System.Threading;
        using Calendar = System.DateTime;

        internal static class Reads {
            internal static DateTime Utc => {|RASM3106:Calendar.UtcNow|};
            internal static Stopwatch Timed => {|RASM3106:Stopwatch.StartNew()|};
            internal static Stopwatch Made => {|RASM3106:new Stopwatch()|};
            internal static long Rate => {|RASM3106:Stopwatch.Frequency|};
            internal static Action<int> Paused => {|RASM3106:Thread.Sleep|};
            internal static DateTimeOffset Injected(TimeProvider time) => time.GetUtcNow();
            internal static DateTime Epoch => DateTime.UnixEpoch;
            internal static string Named => nameof(DateTime.UtcNow);
        }
        """);

    // --- [RASM3107]

    [Fact]
    public Task ReportsSystemClockReadsInALibraryAndIgnoresTheClockPassedAsAValueAndASameNamedMemberOfAnotherProvider() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Library {
            internal static DateTimeOffset Read() => {|RASM3107:TimeProvider.System|}.GetUtcNow();
            internal static DateTime Extended() => {|RASM3107:TimeProvider.System|}.Local();
            internal static TimeZoneInfo Zone => {|RASM3107:TimeProvider.System|}.LocalTimeZone;
            internal static TimeProvider Defaulted(TimeProvider? time) => time ?? TimeProvider.System;
            internal static DateTime Passed() => Local(TimeProvider.System);
            internal static DateTimeOffset Fixed => Frozen.System.GetUtcNow();
            private static DateTime Local(this TimeProvider time) => time.GetLocalNow().DateTime;
        }

        internal sealed class Frozen : TimeProvider {
            internal static new Frozen System { get; } = new();

            public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch;
        }
        """);

    [Fact]
    public Task IgnoresTheSystemClockInACompilationWithAnEntryPointAndStillReportsAmbientReads() => new CSharpCodeFixTest<AmbientClockAnalyzer, EmptyCodeFixProvider> {
        TestState = { OutputKind = OutputKind.ConsoleApplication },
        TestCode = """
            using System;

            Console.WriteLine(TimeProvider.System.GetUtcNow());
            Console.WriteLine({|RASM3106:DateTime.UtcNow|});
            """,
    }.RunAsync(TestContext.Current.CancellationToken);
}
