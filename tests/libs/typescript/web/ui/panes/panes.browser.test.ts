import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it, vi } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { PanesCases } from '#/panes/panes.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

const focus = (name: string) => Effect.sync(() => page.getByRole('separator', { name }).element().focus());

const measures = (name: string, width: number) => Effect.promise(() => expect.poll(() => Math.round(page.getByRole('region', { name, includeHidden: true }).element().getBoundingClientRect().width)).toBe(width));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'follows a hand on a divider, folds past half, opens by key, and evens out by a double press',
    Effect.fnUntraced(function* () {
        const { keys, point, within } = yield* openCase(PanesCases.split);
        const divider = page.getByRole('separator', { name: 'Divider between Layers and Canvas' });
        yield* measures('Layers', 100);
        const at = within(divider);
        yield* point({ ...at(0, 100), keys: '[MouseLeft>]' }, at(50, 100));
        yield* measures('Layers', 150);
        yield* point(at(-95, 100), { keys: '[/MouseLeft]' });
        yield* measures('Layers', 0);
        yield* Effect.sync(() => divider.element().focus());
        yield* keys('{ArrowRight}');
        yield* measures('Layers', 100);
        yield* keys('{Enter}');
        yield* measures('Layers', 0);
        yield* focus('Divider between Canvas and Facts');
        yield* keys('{End}');
        yield* measures('Facts', 0);
        yield* keys('{ArrowLeft}');
        yield* measures('Facts', 100);
        const found = yield* Effect.promise(() => scanAccessibility(page.getByRole('group', { name: 'Drawing' }).element()));

        expect(found).toStrictEqual([]);
    }),
);

it.live(
    'keeps every pane at its smallest size on a narrow screen, and scrolls between them',
    Effect.fnUntraced(function* () {
        yield* openCase(PanesCases.phone);
        yield* measures('Layers', 80);
        yield* measures('Canvas', 160);
        yield* measures('Facts', 80);
        const frame = page.getByRole('group', { name: 'Drawing' }).element();

        expect(frame.scrollWidth).toBeGreaterThan(frame.clientWidth);
    }),
);

it.live(
    'moves a tab into a pane of its own, closes the pane with it, and takes panes back alone',
    Effect.fnUntraced(function* () {
        const { focused, keys, reads } = yield* openCase(PanesCases.workbench);
        yield* reads('Tabs', 'editor: plan section detail');
        yield* press('Move tab to a new pane after');
        yield* reads('Tabs', 'editor: plan section, editor 2: detail');
        yield* Effect.promise(() => userEvent.click(page.getByTitle('Close detail')));
        yield* reads('Tabs', 'editor: plan section');
        yield* press('Reopen closed tab');
        yield* reads('Tabs', 'editor: plan section detail');
        yield* Effect.promise(() => userEvent.click(page.getByRole('tab', { name: 'plan' })));
        yield* keys('{ArrowRight}{Delete}');
        yield* reads('Tabs', 'editor: plan detail');
        yield* focused(page.getByRole('tab', { name: 'detail' }));
        yield* press('Undo');
        yield* reads('Tabs', 'editor: plan detail');
    }),
);

it.live(
    'takes a run of keys on a divider back in one step, and shows a hidden pane again at its size',
    Effect.fnUntraced(function* () {
        const { keys } = yield* openCase(PanesCases.workbench);
        yield* measures('Files', 200);
        yield* focus('Divider between Files and detail');
        yield* keys('{ArrowRight}{ArrowRight}{ArrowRight}');
        yield* measures('Files', 320);
        yield* press('Undo');
        yield* measures('Files', 200);
        yield* press('Hide Files');
        yield* measures('Files', 0);
        yield* press('Show Files');
        yield* measures('Files', 200);
    }),
);

it.live(
    'gives focus back to what a pane last held when a command goes there',
    Effect.fnUntraced(function* () {
        const { focused, keys } = yield* openCase(PanesCases.workbench);
        const text = page.getByRole('textbox', { name: 'Text of detail' });
        yield* Effect.promise(() => userEvent.click(text));
        yield* keys('sill');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'New file' })));
        yield* press('Next pane');
        yield* focused(text);
        yield* Effect.promise(() => expect.element(text).toHaveValue('sill'));
        const found = yield* Effect.promise(() => scanAccessibility(page.getByRole('group', { name: 'Workbench' }).element()));

        expect(found).toStrictEqual([]);
    }),
);

it.live(
    'drags a tab along its strip, out to the side of a pane and back beside another, and puts it back in one step',
    Effect.fnUntraced(function* () {
        const { point, reads } = yield* openCase(PanesCases.workbench);
        const inside = (element: Element, across: number, down = 0.5) => {
            const { left, top, width, height } = element.getBoundingClientRect();
            return { coords: { x: left + width * across, y: top + height * down } };
        };
        const tab = (name: string) => page.getByRole('tab', { name }).element();
        const body = (name: string) => page.getByRole('tabpanel', { name }).element();
        const release = { keys: '[/MouseLeft]' };
        yield* point({ ...inside(tab('detail'), 0.3), keys: '[MouseLeft>]' }, inside(tab('plan'), 0.2), inside(tab('plan'), 0.1), release);
        yield* reads('Tabs', 'editor: detail plan section');
        yield* point({ ...inside(tab('plan'), 0.3), keys: '[MouseLeft>]' }, inside(body('detail'), 0.8), inside(body('detail'), 0.9), release);
        yield* reads('Tabs', 'editor: detail section, editor 2: plan');
        yield* point({ ...inside(tab('section Unsaved changes'), 0.3), keys: '[MouseLeft>]' }, inside(tab('plan'), 0.2), inside(tab('plan'), 0.1), release);
        yield* reads('Tabs', 'editor: detail, editor 2: section plan');
        yield* press('Undo');
        yield* reads('Tabs', 'editor: detail section, editor 2: plan');
    }),
);

it.live(
    'moves a tab by an action wherever a hand can drag it',
    Effect.fnUntraced(function* () {
        const { reads } = yield* openCase(PanesCases.workbench);
        yield* press('Move tab toward the start');
        yield* reads('Tabs', 'editor: plan detail section');
        yield* press('Move tab toward the end');
        yield* reads('Tabs', 'editor: plan section detail');
        yield* press('Move tab to a new pane after');
        yield* press('Previous pane');
        yield* press('Move tab to the next pane');
        yield* reads('Tabs', 'editor: plan, editor 2: detail section');
    }),
);

it.live(
    'lets panes travel after a command, a drop and an undo, and never under a hand on a divider',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(PanesCases.workbench);
        const animate = yield* Effect.acquireRelease(
            Effect.sync(() => vi.spyOn(Element.prototype, 'animate')),
            (spy) => Effect.sync(() => spy.mockRestore()),
        );
        const countTravels = Effect.sync(() => {
            const travels = animate.mock.contexts.filter((element) => element instanceof Element && element.matches('[data-pane], [role=separator]')).length;
            animate.mockClear();
            return travels;
        });
        const divider = within(page.getByRole('separator', { name: 'Divider between Files and detail' }));
        yield* point({ ...divider(0, 100), keys: '[MouseLeft>]' }, divider(40, 100), divider(80, 100), { keys: '[/MouseLeft]' });
        yield* measures('Files', 280);
        yield* Effect.promise(() => document.body.animate([], 100).finished);
        assert.strictEqual(yield* countTravels, 0);
        yield* press('Undo');
        yield* measures('Files', 200);
        assert.isAbove(yield* countTravels, 0);
        yield* press('Hide Files');
        yield* measures('Files', 0);
        assert.isAbove(yield* countTravels, 0);
        yield* Effect.forEach(document.getAnimations(), ({ finished }) => Effect.promise(() => finished), { concurrency: 'unbounded', discard: true });
        const tab = within(page.getByRole('tab', { name: 'plan' }));
        const { width } = page.getByRole('tabpanel', { name: 'detail' }).element().getBoundingClientRect();
        yield* point({ ...tab(10, 10), keys: '[MouseLeft>]' }, tab(width - 60, 100), tab(width - 40, 100), { keys: '[/MouseLeft]' });
        yield* reads('Tabs', 'editor: section detail, editor 2: plan');
        assert.isAbove(yield* countTravels, 0);
    }),
);

it.live(
    'scrolls a pane of plain text by key, and leaves the keys of the browser alone on a divider',
    Effect.fnUntraced(function* () {
        const { keys, heard } = yield* openCase(PanesCases.split);
        const facts = page.getByRole('region', { name: 'Facts' });
        const pressed = yield* heard('keydown');
        yield* Effect.sync(() => page.getByRole('separator', { name: 'Divider between Canvas and Facts' }).element().focus());
        yield* keys('{Control>}{Home}{/Control}');

        expect(pressed().filter(({ defaultPrevented }) => defaultPrevented)).toStrictEqual([]);

        yield* Effect.sync(() => page.getByRole('region', { name: 'Layers' }).element().focus());
        yield* keys('{Tab}{Tab}');
        yield* Effect.promise(() => expect.element(facts).toHaveFocus());
        yield* keys('{End}');
        yield* Effect.promise(() => expect.poll(() => facts.element().scrollTop).toBeGreaterThan(0));
    }),
);

it.live(
    'opens a saved layout with the tab in use in sight',
    Effect.fnUntraced(function* () {
        yield* openCase(PanesCases.saved);
        const list = page.getByRole('tablist').element();
        yield* Effect.promise(() => expect.poll(() => Math.round(page.getByRole('tab', { name: 'sheet 12' }).element().getBoundingClientRect().right - list.getBoundingClientRect().right)).toBeLessThanOrEqual(1));
    }),
);
