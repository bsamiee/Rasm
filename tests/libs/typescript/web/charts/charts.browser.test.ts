import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { Effect } from 'effect';
import { drawChart } from '#/fixtures/drawn-chart.browser';
import { LiveLineCases } from '#/live-line.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps its parts apart and its tooltip opaque on a page with no other stylesheet',
    Effect.fnUntraced(function* () {
        const { container, middle, point } = yield* drawChart(StackedBarCases.sales);
        const others = [...document.styleSheets].filter(({ ownerNode }) => ownerNode?.textContent.includes('Chart-plot') === false);
        const switchTo = (disabled: boolean) =>
            Effect.sync(() => {
                others.forEach((sheet) => {
                    Object.assign(sheet, { disabled });
                });
            });
        yield* Effect.acquireRelease(switchTo(true), () => switchTo(false));
        yield* point(middle('Mar'), 60);
        const caption = yield* Effect.fromNullishOr(container.querySelector('figcaption'));
        const legend = yield* Effect.fromNullishOr(container.querySelector('ul'));
        const { backgroundColor, paddingInlineStart, borderTopLeftRadius } = getComputedStyle(yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-tooltip]')));

        assert.isAbove(legend.getBoundingClientRect().top - caption.getBoundingClientRect().bottom, 2);
        assert.notInclude([paddingInlineStart, borderTopLeftRadius], '0px');
        assert.notStrictEqual(backgroundColor, 'rgba(0, 0, 0, 0)');
    }),
);

it.effect(
    'gives texts the ink of the system in forced colors, and keeps each series in the color of its entry',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ forcedColors: 'active' });
        const { container } = yield* drawChart(StackedBarCases.sales);
        const label = yield* Effect.fromNullishOr(container.querySelector<SVGTextElement>('svg text'));
        const fills = (series: string) => [...container.querySelectorAll(`[data-series=${series}]`)].map((mark) => getComputedStyle(mark).fill);
        const entries = yield* Effect.forEach(container.querySelectorAll('[part~=Chart-legendItem]'), (entry) => Effect.map(Effect.fromNullishOr(entry.querySelector('[part~=Chart-swatch] > *')), (key) => ({ series: entry.textContent, color: getComputedStyle(key).fill })));
        container.style.color = 'CanvasText';

        assert.strictEqual(getComputedStyle(label).fill, getComputedStyle(container).color);
        assert.lengthOf(new Set(entries.map(({ color }) => color)), 3);
        entries.forEach(({ series, color }) => assert.deepStrictEqual([...new Set(fills(series))], [color]));
    }),
);

it.effect(
    'draws its axes twice as strong for a reader who asks for more contrast',
    Effect.fnUntraced(function* () {
        const strokeOf = Effect.fnUntraced(function* () {
            const { container } = yield* drawChart(StackedBarCases.sales);
            return Number.parseFloat(getComputedStyle(yield* Effect.fromNullishOr(container.querySelector('.ts-chart__axes line'))).strokeWidth);
        }, Effect.scoped);
        const usual = yield* strokeOf();
        yield* emulateMedia({ contrast: 'more' });

        assert.strictEqual(yield* strokeOf(), usual * 2);
    }),
);

it.effect(
    'keeps the newest value and its arrow on one line, inside the plot',
    Effect.fnUntraced(function* () {
        const { container } = yield* drawChart(LiveLineCases.paused);
        const badge = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-latest]'));
        const plot = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-plot]'));
        const { height, right } = badge.getBoundingClientRect();

        assert.isBelow(height, 2 * Number.parseFloat(getComputedStyle(badge).lineHeight));
        assert.isBelow(right, plot.getBoundingClientRect().right + 1);
    }),
);
