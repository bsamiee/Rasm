import stylelint, { type Config, type Warning } from 'stylelint';
import taraz from 'stylelint-taraz';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARKS = /[«»]/gu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const mark = (code: string, warnings: readonly Warning[]): string => {
    const lines = code.split('\n');
    const offset = (line: number, column: number): number => lines.slice(0, line - 1).join('\n').length + (line > 1 ? 1 : 0) + column - 1;
    return warnings
        .flatMap(({ line, column, endLine = line, endColumn = column }) => [
            { at: offset(line, column), text: '«', rank: 1 },
            { at: offset(endLine, endColumn), text: '»', rank: line === endLine && column === endColumn ? 2 : 0 },
        ])
        .toSorted((left, right) => right.at - left.at || right.rank - left.rank)
        .reduce((text, { at, text: insert }) => `${text.slice(0, at)}${insert}${text.slice(at)}`, code);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const testRule = (
    name: string,
    {
        setting = true,
        file,
        rules,
        accept = {},
        reject = {},
    }: {
        readonly setting?: unknown;
        readonly file?: string;
        readonly rules?: Config['rules'];
        readonly accept?: Readonly<Record<string, string | readonly string[]>>;
        readonly reject?: Readonly<Record<string, { readonly code: string; readonly text?: string | readonly string[]; readonly fixed?: string }>>;
    },
): void => {
    const ruleName = `taraz/${name}`;
    const lint = async (code: string, fix = false) => {
        const { results, code: output } = await stylelint.lint({ code, fix, computeEditInfo: !fix, ...(file !== undefined && { codeFilename: file }), config: { plugins: [...taraz.plugins], rules: { ...rules, [ruleName]: setting } } });
        return { output, warnings: results.flatMap(({ warnings }) => warnings.filter(({ rule }) => rule === ruleName || rule === 'CssSyntaxError')) };
    };
    describe(ruleName, () => {
        it.for(Object.entries(accept).flatMap(([title, codes]) => [codes].flat().map((code) => [title, code] as const)))('accepts %s: %s', async ([, code], { expect }) => {
            const { warnings } = await lint(code);
            expect(mark(code, warnings)).toBe(code);
        });
        it.for(Object.entries(reject))('reports %s', async ([, { code, text = [], fixed }], { expect }) => {
            const source = code.replaceAll(MARKS, '');
            const { warnings } = await lint(source);
            const [{ range: [start, end], text: insert } = { range: [0, 0], text: '' }] = warnings.length === 1 ? warnings.flatMap(({ fix }) => fix ?? []) : [];
            const { output = '' } = await lint(source, true);
            expect(mark(source, warnings)).toBe(code);
            expect(warnings.slice(0, [text].flat().length).map((warning) => warning.text.replace(` (${ruleName})`, ''))).toStrictEqual([text].flat());
            expect(output).toBe(fixed ?? source);
            expect(warnings.length === 1 ? `${source.slice(0, start)}${insert}${source.slice(end)}` : output).toBe(output);
            const { output: again } = await lint(output, true);
            expect(again).toBe(output);
        });
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
