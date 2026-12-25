import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { Effect } from 'effect';
import { drawChart } from '#/fixtures/drawn-chart.browser';
import { LineCases } from '#/line.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { rule: 'whole hours across the spring clock change in New York', along: 'x', drawn: drawChart(LineCases.clockChange), labels: ['Mar 8', '6:00 AM', '12:00 PM', '6:00 PM', 'Mar 9'] },
    { rule: 'weeks from Sunday in the United States', along: 'x', drawn: drawChart(LineCases.weeks), labels: ['Mar 1', 'Mar 8', 'Mar 15', 'Mar 22', 'Mar 29'] },
    { rule: 'weeks from Monday in Germany', along: 'x', drawn: drawChart(LineCases.german), labels: ['2. März', '9. März', '16. März', '23. März', '30. März'] },
    { rule: 'months of the Persian calendar, the first by its year', along: 'x', drawn: drawChart(LineCases.persian), labels: ['۱۴۰۵', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور', 'مهر'] },
    { rule: 'tenths with a German comma', along: 'y', drawn: drawChart(LineCases.german), labels: ['0', '0,1', '0,2', '0,3', '0,4', '0,5'] },
    { rule: 'thousandths where a step is that small', along: 'y', drawn: drawChart(LineCases.fine), labels: ['1,000', '1,000.005', '1,000.01', '1,000.015', '1,000.02'] },
] as const)(
    'steps an axis by $rule',
    Effect.fnUntraced(function* ({ along, drawn, labels }) {
        const { ticks } = yield* drawn;

        assert.deepStrictEqual(
            ticks(along).map(({ text }) => text),
            [...labels],
        );
    }),
);
