import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { MenuCases } from '#/actions/menu.cases';
import { ToolbarCases } from '#/actions/toolbar.cases';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';

// --- [FIXTURES] ------------------------------------------------------------------------

const bar = page.getByRole('toolbar', { name: 'Text' });

const tool = (name: string) => bar.getByRole('button', { name, exact: true });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'is one stop of the Tab key, whose arrows reach every tool, a drawn one, a menu and a field included',
    Effect.fnUntraced(function* () {
        const { focused, keys, reads } = yield* openCase(MenuCases.english);
        yield* Effect.promise(() => tool('Bold').click());
        yield* reads('Done', 'Bold');
        yield* Effect.promise(() => expect.element(bar.getByRole('group', { name: 'Marks' }).getByRole('button', { name: 'Bold' })).toHaveAttribute('aria-pressed', 'true'));
        yield* keys('{ArrowRight}');
        yield* focused(tool('Italic'));
        yield* keys('{ArrowRight}');
        yield* focused(bar.getByRole('link', { name: 'Source' }));
        yield* keys('{ArrowRight}{Enter}');
        yield* reads('Done', 'Bold Drawn');
        yield* keys('{ArrowRight}');
        yield* focused(tool('More'));
        yield* keys('{ArrowRight}');
        yield* focused(bar.getByRole('textbox', { name: 'Size' }));
        yield* Effect.promise(() => tool('More').click());
        yield* Effect.promise(() => page.getByRole('menuitem', { name: 'Clear' }).click());
        yield* reads('Done', 'Bold Drawn Clear');
    }),
);

it.live(
    'gives up labels and icons where its place is narrow, hands the rest to a menu, and takes all back with the room',
    Effect.fnUntraced(function* () {
        const { container, focused, keys, reads } = yield* openCase(ToolbarCases.plain);
        const button = (name: string) => page.getByRole('button', { name, exact: true });
        const { width } = button('Rectangle').element().getBoundingClientRect();
        yield* Effect.promise(() => expect.element(button('Duplicate')).toBeVisible());
        yield* Effect.promise(() => expect.element(button('Actions')).not.toBeInTheDocument());
        container.style.width = '260px';
        yield* Effect.promise(() => expect.element(button('Actions')).toBeVisible());
        yield* Effect.promise(() => expect.element(button('Duplicate')).not.toBeInTheDocument());

        expect(button('Rectangle').element().getBoundingClientRect().width).toBeLessThan(width / 2);

        yield* Effect.promise(() => button('Rectangle').click());
        yield* keys('{ArrowRight}{ArrowRight}');
        yield* focused(button('Undo'));
        yield* keys('{ArrowRight}{Enter}');
        yield* Effect.promise(() => page.getByRole('menuitem', { name: 'Bring forward' }).click());
        yield* reads('Done', 'Rectangle Bring forward');
        container.style.width = '900px';
        yield* Effect.promise(() => expect.element(button('Bring forward')).toBeVisible());
        yield* Effect.promise(() => expect.element(button('Actions')).not.toBeInTheDocument());
    }),
);

it.live(
    'grows the tool under the pointer and those beside it, and moves none',
    Effect.fnUntraced(function* () {
        yield* openCase(ToolbarCases.plain);
        const button = (name: string) => page.getByRole('button', { name, exact: true });
        const scaleOf = (name: string) => () => getComputedStyle(button(name).element()).scale;
        const { left } = button('Undo').element().getBoundingClientRect();
        yield* Effect.promise(() => button('Ellipse').hover());
        yield* Effect.promise(() => expect.poll(scaleOf('Ellipse')).toBe('1.5'));
        yield* Effect.promise(() => expect.poll(scaleOf('Rectangle')).toBe('1.25'));
        yield* Effect.promise(() => expect.poll(scaleOf('Duplicate')).toBe('1.25'));

        expect(button('Undo').element().getBoundingClientRect().left).toBe(left);
    }),
);
