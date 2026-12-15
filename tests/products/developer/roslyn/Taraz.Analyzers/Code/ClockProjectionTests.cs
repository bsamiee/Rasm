using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ClockProjectionTests : CSharpCodeFixVerifier<TemplateRule> {
    [Fact]
    public Task ReportsAClockBuiltForOneInstant() => VerifyCodeFixAsync(
        """
        using System;
        using NodaTime;
        using NodaTime.Extensions;

        internal static class Timeline {
            internal static Instant Wrapped(TimeProvider clock) => {|TRZ3031:clock.ToClock().GetCurrentInstant()|};

            internal static Instant Static(TimeProvider clock) => {|TRZ3031:Instant.FromDateTimeOffset(clock.GetUtcNow())|};
        }
        """,
        """
        using System;
        using NodaTime;
        using NodaTime.Extensions;

        internal static class Timeline {
            internal static Instant Wrapped(TimeProvider clock) => clock.GetCurrentInstant();

            internal static Instant Static(TimeProvider clock) => clock.GetCurrentInstant();
        }
        """);

    [Fact]
    public Task ReportsReadsWhoseProjectionNamesWhatTheFileLacksWithoutAFix() => VerifyUnfixedAsync(
        """
        using System;
        using NodaTime;
        using NodaTime.Extensions;

        internal sealed class ReadingClock : TimeProvider {
            public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch;

            internal Instant Offset() => {|TRZ3031:GetUtcNow().ToInstant()|};
        }

        internal static class Timeline {
            internal static DateTimeZone Zone(TimeProvider clock) => {|TRZ3031:clock.ToZonedClock().Zone|};
        }
        """);

    [Fact]
    public Task KeepsClockLifetimesAndZonePolicy() => VerifyAnalyzerAsync(
        """
        using System;
        using NodaTime;
        using NodaTime.Extensions;
        using NodaTime.TimeZones;
        using System.Linq.Expressions;

        internal sealed class ReadingClock : TimeProvider {
            internal Instant Parent() => base.GetUtcNow().ToInstant();
        }

        internal static class Timeline {
            internal static Expression<Func<Instant>> Quoted(TimeProvider clock) => () => clock.ToClock().GetCurrentInstant();
            internal static IClock Hold(TimeProvider clock) => clock.ToClock();
            internal static Instant Zoned(TimeProvider clock) => clock.ToZonedClock().GetCurrentInstant();
            internal static DateTimeZone Calendar(TimeProvider clock, CalendarSystem calendar) => clock.ToZonedClock(calendar).Zone;
            internal static DateTimeZone? Optional(TimeProvider? clock) => clock?.ToZonedClock().Zone;
            internal static Instant Read(TimeProvider clock) => clock.GetCurrentInstant();
            internal static DateTimeZone Zone(TimeProvider clock) => BclDateTimeZone.FromTimeZoneInfo(clock.LocalTimeZone);
        }
        """);
}
