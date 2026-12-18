import { ok } from 'node:assert/strict';
import stylelint, { type Config, type Warning } from 'stylelint';
import plugin from 'stylelint-taraz';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MARKS = /[«»]/gv;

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
    }: { readonly setting?: unknown; readonly file?: string; readonly rules?: Config['rules']; readonly accept?: Readonly<Record<string, string>>; readonly reject?: Readonly<Record<string, { readonly code: string; readonly messages?: RegExp | readonly RegExp[]; readonly fixed?: string }>> },
): void => {
    const ruleName = plugin.plugins.find((entry) => entry.ruleName.endsWith(`/${name}`))?.ruleName;
    ok(ruleName !== undefined, `Rule ${name} is not registered`);
    const lint = async (code: string, fix = false) => {
        const { results, code: output } = await stylelint.lint({ code, fix, computeEditInfo: !fix, ...(file !== undefined && { codeFilename: file }), config: { plugins: [...plugin.plugins], rules: { ...rules, [ruleName]: setting } } });
        return { invalidOptions: results.flatMap(({ invalidOptionWarnings }) => invalidOptionWarnings.map(({ text }) => text)), output, warnings: results.flatMap(({ warnings }) => warnings.filter(({ rule }) => rule === ruleName || rule === 'CssSyntaxError')) };
    };
    const accepted = Object.entries(accept);
    const rejected = Object.entries(reject);
    describe(ruleName, () => {
        if (accepted.length > 0) {
            it.for(accepted)('accepts %s', async ([, code], { expect }) => {
                const { invalidOptions, warnings } = await lint(code);
                expect(invalidOptions).toStrictEqual([]);
                expect(mark(code, warnings)).toBe(code);
            });
        }
        if (rejected.length > 0) {
            it.for(rejected)('reports %s', async ([, { code, messages, fixed }], { expect }) => {
                const source = code.replaceAll(MARKS, '');
                const { invalidOptions, warnings } = await lint(source);
                const { output = '' } = await lint(source, true);
                const second = fixed === undefined ? undefined : await lint(output, true);
                expect(invalidOptions).toStrictEqual([]);
                expect(mark(source, warnings)).toBe(code);
                if (messages !== undefined) {
                    const actual = warnings.map(({ text }) => text.replace(` (${ruleName})`, ''));
                    const patterns = [messages].flat();
                    expect(actual).toHaveLength(patterns.length);
                    expect(actual.map((text, index) => ({ text, matches: patterns[index]?.test(text) ?? false }))).toStrictEqual(actual.map((text) => ({ text, matches: true })));
                }
                expect(output).toBe(fixed ?? source);
                if (fixed !== undefined && warnings.length === 1) {
                    const edit = warnings[0]?.fix;
                    expect(edit === undefined ? undefined : `${source.slice(0, edit.range[0])}${edit.text}${source.slice(edit.range[1])}`).toBe(fixed);
                }
                if (second !== undefined) {
                    expect(second.output).toBe(output);
                }
            });
        }
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
