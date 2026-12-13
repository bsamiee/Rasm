import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Theme } from '@rasm/web-ui/theme';
import { Array, Result } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 1000);

const THEMES = Array.make({ state: 'memoized', theme: () => Theme.default }, { state: 'fresh', theme: () => Theme.make({}) });

const STRIP = { heroWidth: 224, neighborScale: 0.825, heroGap: 16, outerGap: 8, coupledGap: 4, mode: 'spatial-anchor' } satisfies Omit<typeof FocusStrip.Layout.Type, 'slots'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const coupled = (left: number, right: number) => left % 8 === 2 && right === left + 1;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-ui', () => {
    it('Theme CSS and shadow CSS materialization and memoization', async ({ bench }) => {
        const css = Result.getOrThrow(Theme.default.toCss());
        const shadow = Result.getOrThrow(Theme.default.toShadowCss());
        assert.include(css, '@layer reset, tokens, base, vendor, components, motion, app;');
        assert.include(css, '@property --radius');
        assert.include(css, '@custom-media --columns-2');
        assert.include(css, '--space-s:');
        assert.include(css, '--ease-spatial:');
        assert.include(shadow, ':host, :host > [popover]');
        assert.notInclude(shadow, '@property');
        assert.notInclude(shadow, '@custom-media');
        const rows = Array.map(THEMES, ({ state, theme }) => [
            BenchmarkCase.sync(bench, `theme.toCss ${state}`, { work: () => Result.getOrThrow(theme().toCss()), validate: (output) => assert.strictEqual(output, css) }),
            BenchmarkCase.sync(bench, `theme.toShadowCss ${state}`, { work: () => Result.getOrThrow(theme().toShadowCss()), validate: (output) => assert.strictEqual(output, shadow) }),
        ]);
        await Oracle.scale(bench, rows);
    });

    it('FocusStrip layout solve and windowed placement sweep', async ({ bench }) => {
        const windowed = FocusStrip.Layout.make({ ...STRIP, slots: 7 });
        const rows = Array.map(SIZES, (count) => {
            const full = FocusStrip.Layout.make({ ...STRIP, slots: count });
            const active = Math.floor(count / 2);
            return [
                BenchmarkCase.sync(bench, `focusStrip.place ${count} items`, {
                    work: () => FocusStrip.place(full, { count, active, coupled }),
                    validate: ({ items, totalWidth, couplings }) => {
                        assert.strictEqual(items.length, count);
                        assert.isAbove(totalWidth, count * full.heroWidth * full.neighborScale);
                        assert.isTrue(items.every((item, slot) => item.index === slot && item.slot === slot && item.active === (slot === active) && item.scale === (slot === active ? 1 : full.neighborScale)));
                        assert.isTrue(Array.window(items, 2).every(([left, right]) => left.x < right.x));
                        assert.strictEqual(couplings.length, Array.makeBy(count - 1, (index) => index).filter((index) => coupled(index, index + 1)).length);
                    },
                    fingerprint: ({ totalWidth, heroX, items, couplings }) => [totalWidth, heroX, items.length, couplings.length],
                }),
                BenchmarkCase.sync(bench, `focusStrip.window+place ${count} items`, {
                    work: () =>
                        Array.makeBy(count, (index) => {
                            const range = FocusStrip.window({ count, active: index, slots: windowed.slots, mode: windowed.mode });
                            return { range, placed: FocusStrip.place(windowed, { count, active: index, window: range, coupled }) };
                        }),
                    validate: (steps) => {
                        assert.strictEqual(steps.length, count);
                        assert.isTrue(
                            steps.every(({ range, placed }, index) => range.beforeCount + (range.end - range.start) + range.afterCount === count && index >= range.start && index < range.end && placed.items.length === range.end - range.start && Array.window(placed.items, 2).every(([left, right]) => left.x < right.x)),
                        );
                    },
                    fingerprint: (steps) => Array.map(steps, ({ placed }) => placed.heroX),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
