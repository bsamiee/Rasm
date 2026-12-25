import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, MutableRef } from 'effect';
import { expect } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { BlockCases } from '#/code/block.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const parts = (container: HTMLElement, name: string) => [...container.querySelectorAll<HTMLElement>(`.part-${name}`)];

const waitUntil = (read: () => unknown, expected: unknown) => Effect.promise(() => expect.poll(read, { timeout: 15_000 }).toEqual(expected));

const click = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name })));

const clean = 'const total = items.reduce((sum, { price }) => sum + price, 0);\n\nexport const label = `Total ${total}`;\nconst old = 1;';

const selected = (container: HTMLElement) => {
    const code = container.querySelector('code');
    getSelection()?.selectAllChildren(code ?? container);
    return getSelection()?.toString().replace(/\n$/v, '');
};

const isAtEnd = ({ scrollTop, scrollHeight, clientHeight }: HTMLElement) => scrollHeight - clientHeight - scrollTop <= 2;

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'colors code, takes its notes out, and gives a selection that is the code without its line numbers',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(BlockCases.source);
        yield* waitUntil(() => container.querySelector("[data-syntax='keyword']")?.textContent.trim(), 'const');

        assert.strictEqual(selected(container), clean);
        assert.deepStrictEqual(
            parts(container, 'CodeBlock-line').map(({ dataset: { line, mark } }) => [line, mark]),
            [
                ['98', undefined],
                ['99', undefined],
                ['100', 'highlighted'],
                ['101', 'deleted'],
            ],
        );
    }),
);

it.live.each([
    { rule: 'of one line each', code: 'a // [!code --]\nb // [!code ++]', visibleCode: 'a\nb', expectedMarks: ['deleted a', 'inserted b'] },
    { rule: 'on a line of its own, for the lines below it', code: '// [!code highlight:2]\na\nb\nc', visibleCode: 'a\nb\nc', expectedMarks: ['highlighted a', 'highlighted b'] },
    { rule: 'from a start to an end, two kinds crossing', code: '// [!code hl:start]\na\n// [!code focus:start]\nb\n// [!code hl:end]\nc\n// [!code focus:end]\nd', visibleCode: 'a\nb\nc\nd', expectedMarks: ['highlighted a', 'highlighted focused b', 'focused c'] },
    { rule: 'from a start to the end of the text', code: 'a\nb // [!code error:start]\nc', visibleCode: 'a\nb\nc', expectedMarks: ['error b', 'error c'] },
    { rule: 'in the comments of four languages', code: '<a> {/* [!code ++] */}\n<b> <!-- [!code --] -->\nc: d; /* [!code hl] */\ne # [!code warning]', visibleCode: '<a>\n<b>\nc: d;\ne', expectedMarks: ['inserted <a>', 'deleted <b>', 'highlighted c: d;', 'warning e'] },
    { rule: 'for a word, on so many lines', code: '// [!code word:foo:1]\nfoo(foo)\nfoo', visibleCode: 'foo(foo)\nfoo', expectedMarks: ['highlighted foo', 'highlighted foo'] },
    { rule: 'after words of a comment, which stay', code: 'a // why [!code ++] [!code focus]', visibleCode: 'a // why', expectedMarks: ['inserted focused a // why'] },
    { rule: 'written to be read, and of no known name', code: `${String.raw`a // [\!code hl]`}\nb // [!code constructor]`, visibleCode: 'a // [!code hl]\nb', expectedMarks: [] },
    { rule: 'past the end and without a start', code: 'a // [!code hl:end]\nb // [!code hl:99]', visibleCode: 'a\nb', expectedMarks: ['highlighted b'] },
    { rule: 'in the options of a fence', code: 'a\nb+\nc\nd', meta: '{1,3-4,9} add={2} /b+/ title="x y.ts"', visibleCode: 'a\nb+\nc\nd', expectedMarks: ['highlighted a', 'inserted highlighted b+', 'highlighted c', 'highlighted d'] },
])(
    'takes notes $rule',
    Effect.fnUntraced(function* ({ code, meta = 'title="x y.ts"', visibleCode, expectedMarks }) {
        const { container } = yield* openCase({ ...BlockCases.source, props: { code, pieces: [], language: '', meta } });
        const lines = parts(container, 'CodeBlock-line');

        assert.strictEqual(lines.map(({ textContent }) => textContent).join(''), visibleCode);
        assert.deepStrictEqual(
            lines.flatMap((line) => [line, ...line.querySelectorAll<HTMLElement>('[data-mark]')]).flatMap(({ dataset: { mark }, textContent }) => (mark === undefined ? [] : [`${mark} ${textContent.trimEnd()}`])),
            expectedMarks,
        );
        assert.strictEqual(container.querySelector('figcaption')?.textContent, 'x y.ts');
    }),
);

it.live(
    'draws the text that arrives at once, and leaves the lines before it alone',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(BlockCases.source);
        yield* waitUntil(() => container.querySelectorAll("[data-syntax='keyword']").length > 1, true);
        const [first] = parts(container, 'CodeBlock-line');
        const mutations = MutableRef.make<readonly MutationRecord[]>([]);
        const observer = new MutationObserver((records) => {
            MutableRef.update(mutations, Array.appendAll(records));
        });
        observer.observe(first ?? container, { childList: true, characterData: true, subtree: true, attributes: true });
        yield* click('Add');
        yield* waitUntil(() => selected(container), `${clean}\nlet more = [`);
        yield* click('Add');
        yield* waitUntil(() => selected(container), `${clean}\nlet more = [1, 2];`);
        yield* waitUntil(() => parts(container, 'CodeBlock-line').at(-1)?.querySelector("[data-syntax='number']")?.textContent, '1');
        observer.disconnect();

        assert.strictEqual(parts(container, 'CodeBlock-line')[0], first);
        assert.deepStrictEqual(MutableRef.get(mutations), []);
    }),
);

it.live(
    'shows terminal output as a terminal ends up showing it, and links to web addresses alone',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(BlockCases.output);
        yield* waitUntil(() => container.querySelector("[style*='--ansi-green']")?.textContent, 'passed');

        assert.strictEqual(selected(container), ['passed tests/line.test.ts (12)', 'Building 100%', 'Error at the log', 'not a link'].join('\n'));
        assert.deepStrictEqual(
            [...container.querySelectorAll('a')].map(({ href, textContent }) => [href, textContent]),
            [['https://example.com/log', 'the log']],
        );
    }),
);

it.live(
    'follows output to its end until a person scrolls away, holds their place, and goes back on request',
    Effect.fnUntraced(function* () {
        const { container, expectFocus } = yield* openCase(BlockCases.streaming);
        const code = parts(container, 'CodeBlock-code')[0] ?? container;
        code.style.blockSize = '240px';
        yield* waitUntil(() => isAtEnd(code), true);
        yield* click('Add');
        yield* waitUntil(() => [code.textContent.includes('step 220'), isAtEnd(code)], [true, true]);
        const { scrollTop } = code;
        yield* Effect.promise(() => userEvent.wheel(code, { delta: { y: -600 } }));
        yield* waitUntil(() => page.getByRole('button', { name: 'Go to the end' }).elements().length, 1);
        yield* waitUntil(() => Math.round(scrollTop - code.scrollTop), 600);
        yield* click('Add');
        yield* waitUntil(() => code.textContent.includes('step 240'), true);

        assert.strictEqual(Math.round(scrollTop - code.scrollTop), 600);

        yield* click('Go to the end');
        yield* waitUntil(() => isAtEnd(code), true);
        yield* expectFocus(page.getByRole('group', { name: 'Build' }));
        yield* click('Add');
        yield* waitUntil(() => [code.textContent.includes('step 260'), isAtEnd(code)], [true, true]);
    }),
);

it.live.each(['the wheel', 'a key'] as const)(
    'lets a person leave the end by %s while output streams in, holds their place, and goes back on request',
    Effect.fnUntraced(function* (input) {
        const { container, keyboard } = yield* openCase(BlockCases.flowing);
        const code = parts(container, 'CodeBlock-code')[0] ?? container;
        code.style.blockSize = '240px';
        const addButton = page.getByRole('button', { name: 'Add' }).element();
        const toEnd = page.getByRole('button', { name: 'Go to the end' });
        const frames = MutableRef.make<readonly { readonly top: number; readonly distance: number }[]>([]);
        const frameCount = MutableRef.make(0);
        const grow = (): void => {
            MutableRef.update(frames, Array.append({ top: code.scrollTop, distance: code.scrollHeight - code.clientHeight - code.scrollTop }));
            (MutableRef.incrementAndGet(frameCount) % 3 === 0 ? addButton : undefined)?.dispatchEvent(new MouseEvent('click', { bubbles: true }));
            (addButton.isConnected ? requestAnimationFrame : undefined)?.(grow);
        };
        const expectMoreLines = Effect.suspend(() => {
            const { scrollHeight } = code;
            MutableRef.set(frames, []);
            return waitUntil(() => code.scrollHeight > scrollHeight + 300, true);
        });
        yield* waitUntil(() => isAtEnd(code), true);
        yield* Effect.sync(() => code.focus());
        requestAnimationFrame(grow);
        yield* expectMoreLines;
        assert.isTrue(MutableRef.get(frames).every(({ distance }) => distance <= 1));
        yield* input === 'a key' ? keyboard('{PageUp}') : Effect.promise(() => userEvent.wheel(code, { delta: { y: -600 } }));
        yield* waitUntil(() => toEnd.elements().length, 1);
        yield* expectMoreLines;
        const { scrollTop } = code;
        yield* expectMoreLines;
        assert.isTrue(MutableRef.get(frames).every(({ top, distance }) => Math.abs(top - scrollTop) <= 1 && distance > 300));
        yield* Effect.sync(() => toEnd.element().dispatchEvent(new MouseEvent('click', { bubbles: true })));
        yield* expectMoreLines;
        assert.isAtMost(MutableRef.get(frames).at(-1)?.distance ?? Infinity, 1);
    }),
);

it.live(
    'leaves a half-written line without color, colors it once it ends, and draws no other line anew',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(BlockCases.arriving);
        const readRoles = (index: number) => [...(parts(container, 'CodeBlock-line')[index]?.querySelectorAll<HTMLElement>('[data-syntax]') ?? [])].map(({ dataset: { syntax } }) => syntax);
        yield* waitUntil(() => readRoles(19).includes('keyword'), true);
        const finishedLines = parts(container, 'CodeBlock-line').slice(0, 20);
        const observer = yield* Effect.acquireRelease(
            Effect.sync(() => new MutationObserver(() => undefined)),
            (mutations) => Effect.sync(() => mutations.disconnect()),
        );
        observer.observe(container, { subtree: true, childList: true, characterData: true, attributes: true });
        yield* click('Add');
        yield* waitUntil(() => parts(container, 'CodeBlock-line')[20]?.textContent, 'const text = "ha');
        yield* Effect.sleep('300 millis');
        const halfWrittenRoles = readRoles(20);
        yield* click('Add');
        yield* waitUntil(() => ['keyword', 'string'].every((role) => readRoles(20).includes(role)), true);
        const redrawnLines = observer.takeRecords().flatMap(({ target }) => finishedLines.filter((line) => line.contains(target)));

        assert.deepStrictEqual([halfWrittenRoles, redrawnLines, parts(container, 'CodeBlock-line').slice(0, 20)], [[], [], finishedLines]);
    }, Effect.scoped),
);

it.live(
    'shows the last lines alone and all of them on request',
    Effect.fnUntraced(function* () {
        const { container, expectFocus } = yield* openCase(BlockCases.tail);
        yield* waitUntil(() => selected(container), '38 step 38\n39 step 39\n40 step 40');
        yield* click('Show all 40 lines');
        yield* waitUntil(() => selected(container)?.split('\n').length, 40);
        yield* expectFocus(page.getByRole('group', { name: 'Build' }));
    }),
);

it.live(
    'names code without a title where a person tabs to it',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(BlockCases.unnamed);
        yield* keyboard('{Tab}{Tab}');
        yield* expectFocus(page.getByRole('group', { name: 'Code' }));
    }),
);

it.live(
    'says in words that nothing was copied',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(BlockCases.failed);
        yield* click('Copy');
        yield* waitUntil(() => container.querySelector('[role=status]')?.textContent, 'Not copied. Select the text and copy it yourself.');

        assert.isAbove(container.querySelector('[role=status]')?.getBoundingClientRect().height ?? 0, 10);
    }),
);
