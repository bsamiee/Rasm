import { assert, it } from '@effect/vitest';
import { activityCalendar } from '@rasm/web-charts/activity-calendar';
import { Array, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'gives every day of a range one cell, in the week and on the weekday its locale has it',
    { start: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4000 })), length: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 400 })), locale: Schema.Literals(['en-US', 'de', 'fa', 'ar-EG']) },
    ({ start, length, locale }) => {
        const from = Temporal.PlainDate.from('2020-01-01').add({ days: start });
        const { days, weeks, weekdays } = activityCalendar({ from, to: from.add({ days: length }) }, new Intl.Locale(locale));
        const places = days.map(({ week, weekday }) => week * 7 + weekday);

        assert.deepStrictEqual(
            days.map(({ date }) => date.toString()),
            Array.makeBy(length + 1, (index) => from.add({ days: index }).toString()),
        );
        assert.deepStrictEqual(
            places,
            places.map((_place, index) => (places[0] ?? 0) + index),
        );
        assert.deepStrictEqual(
            days.map(({ weekday }) => weekdays[weekday]?.dayOfWeek),
            days.map(({ date }) => date.dayOfWeek),
        );
        assert.deepStrictEqual(weeks, [...new Set(days.map(({ week }) => week))]);
        assert.strictEqual(weekdays[0].dayOfWeek, new Intl.Locale(locale).getWeekInfo().firstDay);
    },
);

it('names each month once, in the calendar of the reader', () => {
    const range = { from: Temporal.PlainDate.from('2026-01-29'), to: Temporal.PlainDate.from('2026-04-05') };
    const named = (tag: string) => {
        const { months } = activityCalendar(range, new Intl.Locale(tag));
        return months.map(({ week, date }) => `${week} ${new Intl.DateTimeFormat(tag, { month: 'long' }).format(date)}`);
    };

    assert.deepStrictEqual(named('de'), ['0 Februar', '4 März', '9 April']);
    assert.deepStrictEqual(named('fa'), ['0 بهمن', '3 اسفند', '8 فروردین']);
});

it('is empty for a range that runs backwards', () => {
    const { days, weeks, months } = activityCalendar({ from: Temporal.PlainDate.from('2026-02-02'), to: Temporal.PlainDate.from('2026-02-01') }, new Intl.Locale('en'));

    assert.deepStrictEqual([days, weeks, months], [[], [], []]);
});
