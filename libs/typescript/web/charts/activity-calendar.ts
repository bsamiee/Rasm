import { Locale } from '@rasm/intl/locale';
import { Array, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const activityCalendar = ({ from, to }: { readonly from: Temporal.PlainDate; readonly to: Temporal.PlainDate }, locale: Intl.Locale) => {
    const firstDay = Locale.firstDayOf(locale);
    const { calendar } = new Intl.DateTimeFormat(locale).resolvedOptions();
    const offset = (from.dayOfWeek - firstDay + 7) % 7;
    const dates = Array.unfold(from, (date) => (Temporal.PlainDate.compare(date, to) > 0 ? Option.none() : Option.some([date, date.add({ days: 1 })] as const)));
    const days = dates.map((date, index) => ({ date, week: Math.floor((index + offset) / 7), weekday: (index + offset) % 7 }));
    const monthOf = ({ date }: (typeof days)[number]) => date.withCalendar(calendar).toPlainYearMonth();
    const closings = days.filter(({ weekday }, index) => weekday === 6 || index === days.length - 1);
    return { days, weeks: closings.map(({ week }) => week), months: Array.dedupeAdjacentWith(closings, (one, other) => monthOf(one).equals(monthOf(other))), weekdays: Array.makeBy(7, (index) => from.add({ days: index - offset })) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { activityCalendar };
