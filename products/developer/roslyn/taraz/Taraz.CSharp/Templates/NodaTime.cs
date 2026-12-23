#nullable enable
using NodaTime;
using NodaTime.Extensions;
using NodaTime.TimeZones;

namespace Taraz.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NodaTimeTemplates {
    [Rule("TNET0602")]
    internal static Template[] ClockProjection() => [
        new((TimeProvider clock) => clock.GetCurrentInstant(),
            (TimeProvider clock) => clock.ToClock().GetCurrentInstant(),
            (TimeProvider clock) => Instant.FromDateTimeOffset(clock.GetUtcNow()),
            (TimeProvider clock) => clock.GetUtcNow().ToInstant(),
            (TimeProvider clock) => Instant.FromDateTimeUtc(clock.GetUtcNow().UtcDateTime),
            (TimeProvider clock) => clock.GetUtcNow().UtcDateTime.ToInstant()),
        new((TimeProvider clock) => BclDateTimeZone.FromTimeZoneInfo(clock.LocalTimeZone),
            (TimeProvider clock) => clock.ToZonedClock().Zone),
    ];
}
