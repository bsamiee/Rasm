import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { MenuCases } from '#/actions/menu.cases';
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
