import { assert, describe, it } from '@effect/vitest';
import { CodeHighlighter } from '@rasm/web-ui/code/highlighter';
import { createJavaScriptRegexEngine } from '@shikijs/engine-javascript';
import dracula from '@shikijs/themes/dracula';
import nord from '@shikijs/themes/nord';
import { Terminal } from '@xterm/headless';
import { Array, Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Edit = Schema.Struct({
    position: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
    removedLength: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 6 })),
    insertedTokens: Schema.Array(Schema.Literals(['const a = 1;', '\n', '\r\n', '/*', '*/', '`', '${', '}', '(', ')', '"', '// ', 'x', ' ', 'type T = A<B>;'])).check(Schema.isMaxLength(4)),
});

const Edits = Schema.Array(Edit).check(Schema.isMaxLength(12));

// --- [FIXTURES] ------------------------------------------------------------------------

const grammars = { typescript: () => import('@shikijs/langs/typescript') };

const compiling = (milliseconds: number) => {
    const { createString, createScanner } = createJavaScriptRegexEngine();
    const clock = new Int32Array(new SharedArrayBuffer(4));
    return {
        createString,
        createScanner: (patterns: Parameters<typeof createScanner>[0]) => {
            Atomics.wait(clock, 0, 0, milliseconds);
            return createScanner(patterns);
        },
    };
};

const fresh = (code: string, options: Partial<Parameters<typeof CodeHighlighter.layer>[0]> = {}, language = 'typescript') =>
    Effect.provide(
        CodeHighlighter.use(({ highlight }) => highlight(language, code)),
        CodeHighlighter.layer({ grammars, ...options }),
    );

const texts = (edits: typeof Edits.Type) =>
    Array.scan(edits, 'const a = `b ${c}`;\n/* d */\nlet e = [f];\n', (text, { position, removedLength, insertedTokens }) => {
        const start = Math.floor(position * text.length);
        return `${text.slice(0, start)}${insertedTokens.join('')}${text.slice(start + removedLength)}`;
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('text that changes', () => {
    it.effect.prop(
        'reads a text it knows in part as it reads a new one',
        { edits: Edits },
        Effect.fnUntraced(
            function* ({ edits }) {
                const { highlight } = yield* CodeHighlighter;
                const readings = yield* Effect.forEach(texts(edits), (text) => highlight('typescript', text));
                assert.deepStrictEqual(readings.at(-1), yield* fresh(texts(edits).at(-1) ?? ''));
            },
            Effect.provide(CodeHighlighter.layer({ grammars })),
        ),
    );
});

describe('time limit of a line', () => {
    it.live(
        'reads a line whole when compiling each of its patterns takes longer than a line may take',
        Effect.fnUntraced(function* () {
            const slow = yield* fresh('const a = 1;', { engine: () => Promise.resolve(compiling(60)), tokenizeTimeLimit: '50 millis' });
            assert.deepStrictEqual(slow, yield* fresh('const a = 1;'));
        }),
    );

    it.live(
        'keeps the text of a line too long to read, and reads the line after it as if it began there',
        Effect.fnUntraced(function* () {
            const long = `const list = [${'{ a: [1, "b"] }, '.repeat(20_000)}`;
            const [cut, after] = yield* fresh(`${long}\nconst a = 1;`, { tokenizeTimeLimit: '50 millis' });
            const [alone] = yield* fresh('const a = 1;');
            assert.strictEqual(cut?.map(([text]) => text).join(''), long);
            assert.deepStrictEqual(after, alone);
        }),
    );
});

describe('loading', () => {
    it.effect(
        'fails for a grammar that does not arrive, and reads the same text once it does',
        Effect.fnUntraced(
            function* () {
                const { highlight } = yield* CodeHighlighter;
                const error = yield* Effect.flip(highlight('typescript', 'let a;'));
                const lines = yield* highlight('typescript', 'let a;');
                assert.deepStrictEqual([error.reason._tag, error.subject], ['Missing', 'typescript']);
                assert.deepStrictEqual(lines[0]?.[0], ['let ', 'keyword']);
            },
            (effect) => {
                const loads = [() => Promise.reject(new Error('offline')), grammars.typescript].values();
                return Effect.provide(effect, CodeHighlighter.layer({ grammars: { typescript: () => (loads.next().value ?? grammars.typescript)() } }));
            },
        ),
    );

    it.effect.each([
        { theme: nord, name: 'Nord', keyword: '#81a1c1', string: '#a3be8c' },
        { theme: dracula, name: 'Dracula', keyword: '#ff79c6', string: '#f1fa8c' },
    ])(
        'reads the colors $name publishes',
        Effect.fnUntraced(function* ({ theme, keyword, string }) {
            const { roles } = yield* CodeHighlighter.readTheme(theme);
            assert.deepStrictEqual([roles.keyword.toLowerCase(), roles.string.toLowerCase()], [keyword, string]);
        }),
    );
});

it.effect.each([
    { language: 'typescript', of: 'brackets', code: '[1],'.repeat(50_000), tokens: 200_000 },
    { language: 'ansi', of: 'color codes', code: '\u001B[31ma\u001B[0mb'.repeat(20_000), tokens: 40_000 },
])(
    'reads one line of $tokens $of in a few seconds',
    Effect.fnUntraced(function* ({ language, code, tokens }) {
        const [line] = yield* fresh(code, { tokenizeTimeLimit: '1 minute' }, language);
        assert.strictEqual(line?.length, tokens);
    }),
    10_000,
);

it.effect.prop(
    'reads terminal output as a terminal shows it',
    {
        sequences: Schema.Array(
            Schema.Literals([
                'ab',
                'cde',
                ' ',
                '\r',
                '\b',
                '\u0007',
                '\u001B[31m',
                '\u001B[m',
                '\u001B[1m',
                '\u001B[22m',
                '\u001B[39m',
                '\u001B[38;2;1;2;3m',
                '\u001B[38:2::4:5:6m',
                '\u001B[58;5;9m',
                '\u001B[4:3m',
                '\u001B[K',
                '\u001B[1K',
                '\u001B[2K',
                '\u001B[3C',
                '\u001B[2D',
                '\u001B[5G',
                '\u001B]0;title\u0007',
                '\u001B]8;;https://example.com\u001B\\',
                '\u001B]8;;\u001B\\',
                '\u001B(B',
                '\u001B[?25l',
            ]),
        ).check(Schema.isMaxLength(14)),
    },
    Effect.fnUntraced(function* ({ sequences }) {
        const [line = []] = yield* fresh(sequences.join(''), {}, 'ansi');
        const cells = line.flatMap(([text, style]) => [...text].map((letter) => ({ letter, isColored: typeof style === 'object' && style.color !== undefined, isBold: typeof style === 'object' && style.decorations?.includes('bold') === true })));
        const terminal = new Terminal({ cols: 120, rows: 2, allowProposedApi: true });
        yield* Effect.callback<void>((resume) => terminal.write(sequences.join(''), () => resume(Effect.void)));
        const terminalLine = terminal.buffer.active.getLine(0);
        cells
            .filter(({ letter }) => letter !== ' ')
            .forEach((cell) => {
                const terminalCell = terminalLine?.getCell(cells.indexOf(cell));
                assert.deepStrictEqual(cell, { letter: terminalCell?.getChars(), isColored: terminalCell?.isFgDefault() === false, isBold: terminalCell?.isBold() !== 0 });
            });
        assert.strictEqual(
            cells
                .map(({ letter }) => letter)
                .join('')
                .trimEnd(),
            terminalLine?.translateToString(true).trimEnd(),
        );
    }),
    { arbitrary: { runs: 200 } },
);
