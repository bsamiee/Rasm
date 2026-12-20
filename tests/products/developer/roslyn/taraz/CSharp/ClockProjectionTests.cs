using Microsoft.CodeAnalysis.Testing;
using Xunit;

namespace Taraz.Tests.CSharp;

public sealed class ClockProjectionTests : CodeFixVerifier<TemplateRule, CSharpCodeFix, CSharpCodeFixTest<TemplateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ProjectingOneInstantReadsTheProviderExactlyOnce()
        => VerifyCodeFixAsync(
            """
        using System;
        using NodaTime;
        using NodaTime.Extensions;

        internal static class Timeline {
            internal static Instant Wrapped(TimeProvider clock) => {|TRZ3031:clock.ToClock().GetCurrentInstant()|};

            internal static Instant Utc(TimeProvider clock) => {|TRZ3031:Instant.FromDateTimeUtc(clock.GetUtcNow().UtcDateTime)|};
            internal static Instant Converted(TimeProvider clock) => {|TRZ3031:clock.GetUtcNow().UtcDateTime.ToInstant()|};
            internal static Instant Static(Func<TimeProvider> acquire) => {|TRZ3031:Instant.FromDateTimeOffset(acquire().GetUtcNow())|};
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

            internal Instant Offset() => {|TRZ3031:GetUtcNow().ToInstant()|};

            internal Instant GetCurrentInstant() => Instant.MinValue;
        }

        internal static class Timeline {
            internal static DateTimeZone Zone(TimeProvider clock) => {|TRZ3031:clock.ToZonedClock().Zone|};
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

                    internal Instant Offset() => {|TRZ3031:GetUtcNow().ToInstant()|};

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
