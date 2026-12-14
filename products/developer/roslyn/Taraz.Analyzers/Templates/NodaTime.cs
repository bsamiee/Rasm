#nullable enable
using NodaTime;
using NodaTime.Extensions;
using NodaTime.TimeZones;

namespace Taraz.Analyzers.Templates;

internal static class NodaTimeTemplates {
    [Rule("TRZ3031", "`TimeProvider` projects one instant or zone directly, and an adapter built for a single read is dropped after it.")]
    internal static Template[] ClockProjection() => [
        new((TimeProvider clock) => clock.GetCurrentInstant(),
            (TimeProvider clock) => clock.ToClock().GetCurrentInstant(),
            (TimeProvider clock) => Instant.FromDateTimeOffset(clock.GetUtcNow()),
            (TimeProvider clock) => clock.GetUtcNow().ToInstant()),
        new((TimeProvider clock) => BclDateTimeZone.FromTimeZoneInfo(clock.LocalTimeZone),
            (TimeProvider clock) => clock.ToZonedClock().Zone),
    ];
}
