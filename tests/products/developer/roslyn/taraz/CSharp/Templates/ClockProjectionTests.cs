using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Templates;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClockProjectionTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task ProjectingOneInstantReadsTheProviderExactlyOnce()
        => VerifyAsync(new() {
            Rewrite = static edit => $$"""
            using System;
            using NodaTime;
            using NodaTime.Extensions;

            internal static class Timeline {
                internal static Instant Wrapped(TimeProvider clock) => {{edit("{|TNET0602:clock.ToClock().GetCurrentInstant()|}", "clock.GetCurrentInstant()")}};

                internal static Instant Utc(TimeProvider clock) => {{edit("{|TNET0602:Instant.FromDateTimeUtc(clock.GetUtcNow().UtcDateTime)|}", "clock.GetCurrentInstant()")}};
                internal static Instant Converted(TimeProvider clock) => {{edit("{|TNET0602:clock.GetUtcNow().UtcDateTime.ToInstant()|}", "clock.GetCurrentInstant()")}};
                internal static Instant Static(Func<TimeProvider> acquire) => {{edit("{|TNET0602:Instant.FromDateTimeOffset(acquire().GetUtcNow())|}", "acquire().GetCurrentInstant()")}};
            }
            """,
        });

    [Fact]
    public Task QualifiesAnUnimportedTypeAndPreservesAReadWhenAnInstanceMethodShadowsTheExtension()
        => VerifyAsync(new() {
            FixedState = { MarkupHandling = MarkupMode.Allow },
            Rewrite = static edit => $$"""
            using System;
            using NodaTime;
            using NodaTime.Extensions;

            internal sealed class ReadingClock : TimeProvider {
                public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch;

                internal Instant Offset() => {|TNET0602:GetUtcNow().ToInstant()|};

                internal Instant GetCurrentInstant() => Instant.MinValue;
            }

            internal static class Timeline {
                internal static DateTimeZone Zone(TimeProvider clock) => {{edit(
                    "{|TNET0602:clock.ToZonedClock().Zone|}", "NodaTime.TimeZones.BclDateTimeZone.FromTimeZoneInfo(clock.LocalTimeZone)")}};
            }
            """,
        });

    [Fact]
    public Task KeepsClockLifetimesAndZonePolicy()
        => VerifyAnalyzerAsync(
            """
        using System;
        using NodaTime;
        using NodaTime.Extensions;
        using System.Linq.Expressions;

        internal sealed class ReadingClock : TimeProvider {
            internal Instant Parent() => base.GetUtcNow().ToInstant();
        }

        internal static class Timeline {
            internal static Expression<Func<Instant>> Quoted(TimeProvider clock) => () => clock.ToClock().GetCurrentInstant();
            internal static Instant Unspecified(TimeProvider clock) => Instant.FromDateTimeUtc(clock.GetUtcNow().DateTime);
            internal static IClock Hold(TimeProvider clock) => clock.ToClock();
            internal static Instant Zoned(TimeProvider clock) => clock.ToZonedClock().GetCurrentInstant();
            internal static DateTimeZone Calendar(TimeProvider clock, CalendarSystem calendar) => clock.ToZonedClock(calendar).Zone;
            internal static DateTimeZone? Optional(TimeProvider? clock) => clock?.ToZonedClock().Zone;
        }
        """);
}
