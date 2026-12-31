import stylelint, { type Config } from 'stylelint';
import plugin from 'stylelint-taraz';
import { describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const MARKS = /[«»]/gv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const testRule = (
    name: string,
    {
        setting = true,
        file,
        rules,
        accept = {},
        reject = {},
    }: { readonly setting?: unknown; readonly file?: string; readonly rules?: Config['rules']; readonly accept?: Readonly<Record<string, string>>; readonly reject?: Readonly<Record<string, { readonly code: string; readonly messages?: RegExp | readonly RegExp[]; readonly fixed?: string }>> },
): void => {
    const ruleName = `taraz/${name}`;
    const cases: typeof reject = Object.fromEntries([...Object.entries(accept).map(([title, code]) => [`accepts ${title}`, { code }] as const), ...Object.entries(reject).map(([title, row]) => [`reports ${title}`, row] as const)]);
    const lint = (code: string, fix = false) => stylelint.lint({ code, fix, computeEditInfo: !fix, ...(file !== undefined && { codeFilename: file }), config: { plugins: [...plugin.plugins], rules: { ...rules, [ruleName]: setting } } });

    describe(ruleName, () => {
        it.for(Object.entries(cases))('%s', async ([, { code, messages = [], fixed }], { expect }) => {
            const source = code.replaceAll(MARKS, '');
            const expected = fixed ?? source;
            const starts = [0, ...source.matchAll(/\n/gv).map(({ index }) => index + 1)];
            const offset = (line: number, column: number): number => (starts[line - 1] ?? Number.NaN) + column - 1;
            const patterns = [messages].flat();
            const { results } = await lint(source);
            const warnings = results.flatMap((result) => result.warnings.filter(({ rule }) => rule === ruleName || rule === 'CssSyntaxError'));

            const markedCode = warnings
                .flatMap(({ line, column, endLine = line, endColumn = column }) => [
                    { position: offset(line, column), text: '«', rank: 1 },
                    { position: offset(endLine, endColumn), text: '»', rank: line === endLine && column === endColumn ? 2 : 0 },
                ])
                .toSorted((left, right) => right.position - left.position || right.rank - left.rank)
                .reduce((text, { position, text: insert }) => `${text.slice(0, position)}${insert}${text.slice(position)}`, source);

            expect(results.flatMap(({ invalidOptionWarnings }) => invalidOptionWarnings)).toStrictEqual([]);
            expect(markedCode).toBe(code);
            expect(warnings.slice(0, patterns.length).map(({ text }) => text)).toStrictEqual(patterns.map((pattern): unknown => expect.stringMatching(pattern)));

            const { code: output } = await lint(source, true);
            const edit = warnings[0]?.fix;
            const applied = edit === undefined ? source : `${source.slice(0, edit.range[0])}${edit.text}${source.slice(edit.range[1])}`;

            expect(output).toBe(expected);
            expect(warnings.length === 1 ? applied : output).toBe(expected);
            await (expected === source ? undefined : expect(lint(expected, true)).resolves.toMatchObject({ code: expected }));
        });
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
