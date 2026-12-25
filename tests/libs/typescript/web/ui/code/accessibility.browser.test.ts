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
            { name: 'every role of a theme', state: BlockCases.roles, selector: '[data-syntax=regexp]' },
            { name: 'code with marked lines', state: BlockCases.source, selector: '[data-syntax=keyword]' },
            { name: 'terminal output', state: BlockCases.output, selector: '[data-decoration=bold]' },
            { name: 'output still arriving', state: BlockCases.streaming, selector: '[data-decoration=dim]' },
            { name: 'a change in one column', state: DiffCases.joined, selector: '[data-syntax=keyword]' },
            { name: 'a change in two columns', state: DiffCases.beside, selector: '[data-syntax=keyword]' },
            { name: 'a change to decide on', state: DiffCases.decided, selector: '[data-syntax=keyword]' },
            { name: 'an editor', state: EditorCases.code, selector: '.cm-line [data-syntax=keyword]' },
            { name: 'an editor of prose', state: EditorCases.prose, selector: '.cm-content' },
        ],
        (colorScheme, row) => ({ colorScheme, ...row }),
    ),
)(
    'draws $name readable and reachable, $colorScheme',
    Effect.fnUntraced(function* ({ colorScheme, state, selector }) {
        yield* emulateMedia({ colorScheme });
        const { container } = yield* openCase(state);
        yield* Effect.promise(() => expect.poll(() => container.querySelector(selector), { timeout: 15_000 }).not.toBeNull());

        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.live(
    'keeps its signs where the system sets the colors',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ forcedColors: 'active' });
        const { container } = yield* openCase(BlockCases.source);
        yield* Effect.promise(() => expect.poll(() => container.querySelector('[data-mark=deleted]'), { timeout: 15_000 }).not.toBeNull());
        const copyButton = Array.fromNullishOr(container.querySelector("[part~='CodeBlock-copy']"));
        const { container: diff } = yield* openCase(DiffCases.joined);
        yield* Effect.promise(() => expect.poll(() => diff.querySelector('[data-change=insert]'), { timeout: 15_000 }).not.toBeNull());
        const readEdges = (selector: string) => [...diff.querySelectorAll(selector)].map((row) => getComputedStyle(row).borderInlineStartColor);
        const unchangedColors = readEdges("[part~='CodeDiff-row']:not([data-change=insert], [data-change=delete])");

        assert.deepStrictEqual(
            copyButton.map((button) => getComputedStyle(button, '::before').backgroundColor),
            copyButton.map((button) => getComputedStyle(button).color),
        );
        assert.lengthOf(copyButton, 1);
        assert.isNotEmpty(unchangedColors);
        assert.notIncludeMembers(unchangedColors, readEdges('[data-change=insert]'));
    }),
);

it.live(
    'leaves the start of each line free of the copy button in a page from right to left',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(BlockCases.unnamed);
        container.dir = 'rtl';
        const [block, copyButton] = ["[part~='CodeBlock']", "[part~='CodeBlock-copy']"].flatMap((selector) => Array.fromNullishOr(container.querySelector(selector)?.getBoundingClientRect()));

        assert.isAbove(copyButton?.left ?? 0, ((block?.left ?? 0) + (block?.right ?? 0)) / 2);
    }),
);

it.live(
    'names an editor from its first frame, and says how to leave it by keyboard',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(EditorCases.code);
        yield* Effect.promise(() => expect.poll(() => container.querySelector('.cm-content')?.ariaLabel, { timeout: 15_000 }).toBe('Left'));

        assert.strictEqual(container.querySelector('.cm-content')?.getAttribute('aria-description'), 'Tab indents. Press Escape, then Tab to leave.');
    }),
);
