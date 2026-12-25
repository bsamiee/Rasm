import type { Format } from '@rasm/intl/format';
import { Function } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const calendarOf = Function.memoize((format: Format) => {
    const { timeZone, calendar, locale } = new Intl.DateTimeFormat(format.locales, format.dateTimeFormat).resolvedOptions();
    return { timeZone, calendar, firstDay: new Intl.Locale(locale).getWeekInfo().firstDay };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { calendarOf };
