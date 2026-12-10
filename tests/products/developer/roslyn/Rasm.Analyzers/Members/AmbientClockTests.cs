using Microsoft.CodeAnalysis;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AmbientClockTests : CSharpAnalyzerVerifier<AmbientClockAnalyzer> {

    // --- [RASM3106]

    [Fact]
    public Task ReportsAllTwelveAmbientClockReadingsWithRemediesAndIgnoresInjectedClockAndNameof() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Diagnostics;
        using System.Threading;
        using NodaTime;
        using Calendar = System.DateTime;

        internal static class Reads {
            internal static DateTime LocalNow => {|#0:DateTime.Now|};
            internal static DateTime UtcNow => {|#1:Calendar.UtcNow|};
            internal static DateTime Today => {|#2:DateTime.Today|};
            internal static DateTimeOffset OffsetNow => {|#3:DateTimeOffset.Now|};
            internal static DateTimeOffset OffsetUtc => {|#4:DateTimeOffset.UtcNow|};
            internal static int Ticks => {|#5:Environment.TickCount|};
            internal static long Ticks64 => {|#6:Environment.TickCount64|};
            internal static Stopwatch Timed => {|#7:Stopwatch.StartNew()|};
            internal static Stopwatch Made => {|#8:new Stopwatch()|};
            internal static long Rate => {|#9:Stopwatch.Frequency|};
            internal static long ProviderRate(TimeProvider time) => {|#10:time.TimestampFrequency|};
            internal static IClock Noda => {|#11:SystemClock.Instance|};
            internal static Action<int> PausedInt => {|#12:Thread.Sleep|};
            internal static void PausedSpan(TimeSpan span) => {|#13:Thread.Sleep(span)|};
            internal static DateTimeOffset Injected(TimeProvider time) => time.GetUtcNow();
            internal static long Stamp(TimeProvider time) => time.GetTimestamp();
            internal static DateTime Epoch => DateTime.UnixEpoch;
            internal static string Named => nameof(DateTime.UtcNow) + nameof(SystemClock.Instance);
        }
        """,
        Diagnostic("RASM3106").WithLocation(0).WithArguments("DateTime.Now", "read `GetLocalNow()` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(1).WithArguments("Calendar.UtcNow", "read `GetUtcNow()` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(2).WithArguments("DateTime.Today", "read `GetLocalNow().Date` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(3).WithArguments("DateTimeOffset.Now", "read `GetLocalNow()` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(4).WithArguments("DateTimeOffset.UtcNow", "read `GetUtcNow()` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(5).WithArguments("Environment.TickCount", "read `GetTimestamp()` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(6).WithArguments("Environment.TickCount64", "read `GetTimestamp()` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(7).WithArguments("Stopwatch.StartNew()", "read `GetTimestamp()` and `GetElapsedTime(start)` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(8).WithArguments("new Stopwatch()", "read `GetTimestamp()` and `GetElapsedTime(start)` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(9).WithArguments("Stopwatch.Frequency", "read `GetTimestamp()` and `GetElapsedTime(start)` from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(10).WithArguments("time.TimestampFrequency", "call `GetElapsedTime(start)` on the `TimeProvider` in place of the timestamp ratio"),
        Diagnostic("RASM3106").WithLocation(11).WithArguments("SystemClock.Instance", "read time from a `TimeProvider` argument"),
        Diagnostic("RASM3106").WithLocation(12).WithArguments("Thread.Sleep", "await `Task.Delay(delay, timeProvider)`"),
        Diagnostic("RASM3106").WithLocation(13).WithArguments("Thread.Sleep(span)", "await `Task.Delay(delay, timeProvider)`"));

    // --- [RASM3107]

    [Fact]
    public Task ReportsSystemClockReadsInALibraryAndIgnoresTheClockPassedAsAValueAndASameNamedMemberOfAnotherProvider() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Library {
            internal static DateTimeOffset Read() => {|#0:TimeProvider.System|}.GetUtcNow();
            internal static DateTime Extended() => {|#1:TimeProvider.System|}.Local();
            internal static TimeZoneInfo Zone => {|#2:TimeProvider.System|}.LocalTimeZone;
            internal static TimeProvider Defaulted(TimeProvider? time) => time ?? TimeProvider.System;
            internal static DateTime Passed() => Local(TimeProvider.System);
            internal static DateTimeOffset Fixed => Frozen.System.GetUtcNow();
            private static DateTime Local(this TimeProvider time) => time.GetLocalNow().DateTime;
        }

        internal sealed class Frozen : TimeProvider {
            internal static new Frozen System { get; } = new();

            public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch;
        }
        """,
        Diagnostic("RASM3107").WithLocation(0).WithArguments("TimeProvider.System"),
        Diagnostic("RASM3107").WithLocation(1).WithArguments("TimeProvider.System"),
        Diagnostic("RASM3107").WithLocation(2).WithArguments("TimeProvider.System"));

    [Fact]
    public Task IgnoresTheSystemClockInACompilationWithAnEntryPointAndStillReportsAmbientReads() => VerifyAsync(
        new() {
            OutputKind = OutputKind.ConsoleApplication,
            TestCode = """
                using System;

                Console.WriteLine(TimeProvider.System.GetUtcNow());
                Console.WriteLine({|#0:DateTime.UtcNow|});
                """,
        },
        Diagnostic("RASM3106").WithLocation(0).WithArguments("DateTime.UtcNow", "read `GetUtcNow()` from a `TimeProvider` argument"));
}
