import { Locale } from '@rasm/intl/locale';
import { Array, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const activityCalendar = ({ from, to }: { readonly from: Temporal.PlainDate; readonly to: Temporal.PlainDate }, locale: Intl.Locale) => {
    const { daysInWeek } = from;
    const firstDay = Locale.firstDayOf(locale);
    const { calendar } = new Intl.DateTimeFormat(locale).resolvedOptions();
    const offset = (from.dayOfWeek - firstDay + daysInWeek) % daysInWeek;
    const dates = Array.unfold(from, (date) => (Temporal.PlainDate.compare(date, to) > 0 ? Option.none() : Option.some([date, date.add({ days: 1 })] as const)));
    const days = dates.map((date, index) => ({ date, week: Math.floor((index + offset) / daysInWeek), weekday: (index + offset) % daysInWeek }));
    const monthOf = ({ date }: (typeof days)[number]) => date.withCalendar(calendar).toPlainYearMonth();
    const closings = days.filter(({ weekday }, index) => weekday === daysInWeek - 1 || index === days.length - 1);
    return { days, weeks: closings.map(({ week }) => week), months: Array.dedupeAdjacentWith(closings, (one, other) => monthOf(one).equals(monthOf(other))), weekdays: Array.makeBy(daysInWeek, (index) => from.add({ days: index - offset })) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { activityCalendar };
