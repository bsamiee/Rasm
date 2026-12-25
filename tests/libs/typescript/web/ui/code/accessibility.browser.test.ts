import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { expect } from 'vitest';
import { BlockCases } from '#/code/block.cases';
import { DiffCases } from '#/code/diff.cases';
import { EditorCases } from '#/code/editor.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(
    Array.cartesianWith(
        ['light', 'dark'] as const,
        [
            { name: 'every role of a theme', state: BlockCases.roles, shows: '[data-syntax=regexp]' },
            { name: 'code with marked lines', state: BlockCases.source, shows: '[data-syntax=keyword]' },
            { name: 'terminal output', state: BlockCases.output, shows: '[data-decoration=bold]' },
            { name: 'output still arriving', state: BlockCases.streaming, shows: '[data-decoration=dim]' },
            { name: 'a change in one column', state: DiffCases.joined, shows: '[data-syntax=keyword]' },
            { name: 'a change in two columns', state: DiffCases.beside, shows: '[data-syntax=keyword]' },
            { name: 'an editor', state: EditorCases.code, shows: '.cm-line [data-syntax=keyword]' },
            { name: 'an editor of prose', state: EditorCases.prose, shows: '.cm-content' },
        ],
        (colorScheme, drawn) => ({ colorScheme, ...drawn }),
    ),
)(
    'draws $name readable and reachable, $colorScheme',
    Effect.fnUntraced(function* ({ colorScheme, state, shows }) {
        yield* emulateMedia({ colorScheme });
        const { container } = yield* openCase(state);
        yield* Effect.promise(() => expect.poll(() => container.querySelector(shows), { timeout: 15_000 }).not.toBeNull());

        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);
