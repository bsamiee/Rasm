import stylelint, { type Config } from 'stylelint';
import plugin from 'stylelint-taraz';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARKS = /[«»]/gv;

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    const lint = async (code: string, fix = false) => {
        const { results, code: output } = await stylelint.lint({ code, fix, computeEditInfo: !fix, ...(file !== undefined && { codeFilename: file }), config: { plugins: [...plugin.plugins], rules: { ...rules, [ruleName]: setting } } });
        const warnings = results.flatMap((result) => result.warnings.filter(({ rule }) => rule === ruleName || rule === 'CssSyntaxError'));
        const lines = code.split('\n');
        const offset = (line: number, column: number): number => lines.slice(0, line - 1).join('\n').length + (line > 1 ? 1 : 0) + column - 1;
        const marked = warnings
            .flatMap(({ line, column, endLine = line, endColumn = column }) => [
                { at: offset(line, column), text: '«', rank: 1 },
                { at: offset(endLine, endColumn), text: '»', rank: line === endLine && column === endColumn ? 2 : 0 },
            ])
            .toSorted((left, right) => right.at - left.at || right.rank - left.rank)
            .reduce((text, { at, text: insert }) => `${text.slice(0, at)}${insert}${text.slice(at)}`, code);
        return { invalidOptions: results.flatMap(({ invalidOptionWarnings }) => invalidOptionWarnings.map(({ text }) => text)), marked, output, warnings };
    };
    describe(ruleName, () => {
        it.for(Object.entries(cases))('%s', async ([, { code, messages = [], fixed }], { expect }) => {
            const source = code.replaceAll(MARKS, '');
            const patterns = [messages].flat();
            const { invalidOptions, marked, warnings } = await lint(source);
            const [{ range: [start, end], text: insert } = { range: [0, 0], text: '' }] = warnings.length === 1 ? warnings.flatMap(({ fix }) => fix ?? []) : [];
            const { output = '' } = await lint(source, true);
            const { output: again } = await lint(output, true);

            expect(invalidOptions).toStrictEqual([]);
            expect(marked).toBe(code);
            expect(warnings.slice(0, patterns.length).map(({ text }) => text)).toStrictEqual(patterns.map((pattern): unknown => expect.stringMatching(pattern)));
            expect(output).toBe(fixed ?? source);
            expect(warnings.length === 1 ? `${source.slice(0, start)}${insert}${source.slice(end)}` : output).toBe(output);
            expect(again).toBe(output);
        });
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
