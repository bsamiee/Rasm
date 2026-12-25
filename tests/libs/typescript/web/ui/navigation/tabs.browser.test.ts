import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { actWhenDrawn } from '@rasm/testing/web/act-when-drawn';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { NavigationTabsCases } from '#/navigation/tabs.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const findTab = (name: string) => page.getByRole('tab', { name, exact: true });

const isSelected = (name: string) =>
    Effect.promise(async () => {
        await expect.element(findTab(name)).toHaveAttribute('aria-selected', 'true');
        await expect.element(page.getByRole('tabpanel', { name })).toBeVisible();
    });

const press = (key: string) => Effect.promise(() => userEvent.keyboard(key));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'opens at the first tab with nobody holding it, and turns to another by arrow and Enter',
    Effect.fnUntraced(function* () {
        const { container, expectStatus } = yield* openCase(NavigationTabsCases.three);
        yield* isSelected('Plan');
        yield* Effect.promise(() => userEvent.click(findTab('Section')));
        yield* isSelected('Section');
        yield* press('{ArrowRight}{Enter}');
        yield* isSelected('Detail');
        yield* expectStatus('Reports', 'Section Detail');
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.live(
    'draws the contents of a tab in their place at once, while the last ones still fade above them',
    Effect.fnUntraced(function* () {
        yield* openCase(NavigationTabsCases.three);
        const measureTops = () => [page.getByRole('button', { name: 'Close Section' }), page.getByText('Below the tabs')].map((locator) => locator.element().getBoundingClientRect().top);
        const { answer } = yield* actWhenDrawn('[role="tabpanel"][data-ending-style]', measureTops);
        yield* Effect.promise(() => userEvent.click(findTab('Section')));
        const tops = yield* answer;
        yield* Effect.promise(() => expect.poll(() => document.querySelector('[role="tabpanel"][data-ending-style]')).toBeNull());
        assert.deepStrictEqual(measureTops(), tops);
    }),
);

it.live(
    'gives way to the next tab once the current one is gone, and to the one before from the last',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(NavigationTabsCases.three);
        yield* Effect.promise(() => userEvent.click(findTab('Section')));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Close Section' })));
        yield* isSelected('Detail');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Close Detail' })));
        yield* isSelected('Plan');
        yield* expectStatus('Reports', 'Section Detail Plan');
    }),
);

it.live(
    'says why a tab is off, and never opens it',
    Effect.fnUntraced(function* () {
        yield* openCase(NavigationTabsCases.disabled);
        yield* Effect.promise(() => expect.element(findTab('Section')).toHaveAccessibleDescription('Nothing in it yet'));
        yield* Effect.promise(() => userEvent.click(findTab('Section'), { force: true }));
        yield* isSelected('Plan');
    }),
);

it.live(
    'keeps what lies below in its place between tabs of different heights',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(NavigationTabsCases.longest);
        const measureTop = () => page.getByText('Below the tabs').element().getBoundingClientRect().top;
        const top = measureTop();
        yield* Effect.promise(() => userEvent.click(findTab('Detail')));
        yield* isSelected('Detail');
        assert.strictEqual(measureTop(), top);
        yield* Effect.promise(() => expect.poll(() => page.getByRole('tabpanel').elements().length).toBe(1));
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.live(
    'brings a tab beyond the edge of its strip into sight, and leaves the page where it was',
    Effect.fnUntraced(function* () {
        yield* openCase(NavigationTabsCases.twelve);
        const list = page.getByRole('tablist').element();
        findTab('Site').element().focus();
        yield* press('{End}{Enter}');
        yield* isSelected('Joint');
        yield* Effect.promise(() => expect.poll(() => Math.round(findTab('Joint').element().getBoundingClientRect().right - list.getBoundingClientRect().right)).toBeLessThanOrEqual(0));
        assert.strictEqual(scrollY, 0);
    }),
);

it.live(
    'steps to the left in a Persian page',
    Effect.fnUntraced(function* () {
        yield* openCase(NavigationTabsCases.persian);
        findTab('نقشه').element().focus();
        yield* press('{ArrowLeft}{Enter}');
        yield* isSelected('برش');
    }),
);

it.live.each([
    { state: NavigationTabsCases.twelve, side: 'right' },
    { state: NavigationTabsCases.twelvePersian, side: 'left' },
] as const)('fades the tabs out at the $side, where more follow', ({ state, side }) =>
    Effect.gen(function* () {
        yield* openCase(state);
        const { maskImage } = getComputedStyle(page.getByRole('tablist').element());
        assert.include(maskImage, `to ${side}`);
    }),
);
