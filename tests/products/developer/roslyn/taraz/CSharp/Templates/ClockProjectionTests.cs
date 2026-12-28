using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.Templates;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClockProjectionTests : CSharpRuleTest<TemplateRule> {
    [Fact]
    public Task ProjectingOneInstantReadsTheProviderExactlyOnce()
        => VerifyCodeFixAsync(
            """
        using System;
        using NodaTime;
        using NodaTime.Extensions;

        internal static class Timeline {
            internal static Instant Wrapped(TimeProvider clock) => {|TNET0602:clock.ToClock().GetCurrentInstant()|};

            internal static Instant Utc(TimeProvider clock) => {|TNET0602:Instant.FromDateTimeUtc(clock.GetUtcNow().UtcDateTime)|};
            internal static Instant Converted(TimeProvider clock) => {|TNET0602:clock.GetUtcNow().UtcDateTime.ToInstant()|};
            internal static Instant Static(Func<TimeProvider> acquire) => {|TNET0602:Instant.FromDateTimeOffset(acquire().GetUtcNow())|};
        }
        """,
            """
        using System;
        using NodaTime;
        using NodaTime.Extensions;

        internal static class Timeline {
            internal static Instant Wrapped(TimeProvider clock) => clock.GetCurrentInstant();

            internal static Instant Utc(TimeProvider clock) => clock.GetCurrentInstant();
            internal static Instant Converted(TimeProvider clock) => clock.GetCurrentInstant();
            internal static Instant Static(Func<TimeProvider> acquire) => acquire().GetCurrentInstant();
        }
        """);

    [Fact]
    public Task QualifiesAnUnimportedTypeAndPreservesAReadWhenAnInstanceMethodShadowsTheExtension()
        => new CSharpCodeFixTest<TemplateRule, CSharpCodeFix> {
            TestCode = """
        using System;
        using NodaTime;
        using NodaTime.Extensions;

        internal sealed class ReadingClock : TimeProvider {
            public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch;

            internal Instant Offset() => {|TNET0602:GetUtcNow().ToInstant()|};

            internal Instant GetCurrentInstant() => Instant.MinValue;
        }

        internal static class Timeline {
            internal static DateTimeZone Zone(TimeProvider clock) => {|TNET0602:clock.ToZonedClock().Zone|};
        }
        """,
            FixedState = {
                Sources = {
                    """
                using System;
                using NodaTime;
                using NodaTime.Extensions;

                internal sealed class ReadingClock : TimeProvider {
                    public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch;

                    internal Instant Offset() => {|TNET0602:GetUtcNow().ToInstant()|};

                    internal Instant GetCurrentInstant() => Instant.MinValue;
                }

                internal static class Timeline {
                    internal static DateTimeZone Zone(TimeProvider clock) => NodaTime.TimeZones.BclDateTimeZone.FromTimeZoneInfo(clock.LocalTimeZone);
                }
                """,
                },
                MarkupHandling = MarkupMode.Allow,
            },
        }.RunAsync(TestContext.Current.CancellationToken);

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
