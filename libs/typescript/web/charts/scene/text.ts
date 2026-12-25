import type { Format } from '@rasm/format/format';
import type { ChartValue } from '@tanstack/charts/types';
import { Match } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SETTINGS: ReadonlySet<string> = new Set<keyof Intl.DateTimeFormatOptions>(['calendar', 'hour12', 'hourCycle', 'numberingSystem', 'timeZone']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const textOf = (format: Format) => {
    const { timeZone } = new Intl.DateTimeFormat(format.locales, format.dateTimeFormat).resolvedOptions();
    const stated = Object.keys(format.dateTimeFormat ?? {}).some((option) => !SETTINGS.has(option));
    return Match.type<ChartValue>().pipe(
        Match.when(Match.string, (value) => value),
        Match.when(Match.number, (value) => format.number(value)),
        Match.orElse((value) => {
            const at = Temporal.Instant.fromEpochMilliseconds(value.getTime());
            const zoned = at.toZonedDateTimeISO(timeZone);
            return format.date(at, stated ? undefined : { dateStyle: 'medium', ...(!zoned.equals(zoned.startOfDay()) && { timeStyle: 'medium' }) });
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { textOf };
