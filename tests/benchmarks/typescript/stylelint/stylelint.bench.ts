import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import plugins from '@rasm/stylelint';
import modern from '@rasm/stylelint/configs/modern';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Formatter, Option, Predicate, Record, String, Struct } from 'effect';
import stylelint, { type Config, type LinterResult } from 'stylelint';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOP = resolve(import.meta.dirname, '../../../..');
const REPO_CONFIG = join(TOP, '.config/stylelint.config.ts');
const ENTRIES = ['@rasm/stylelint', '@rasm/stylelint/theme-loader'];
const STRESS = { file: join(import.meta.dirname, 'stress.css'), rules: 500 };
const STRESS_SHEET = [
    '@layer tokens, components;',
    '@custom-media --wide (width >= 48rem);',
    '@property --progress { syntax: "<number>"; inherits: false; initial-value: 0; }',
    '@function --step(--n <number>) returns <length> { result: calc(var(--n) * 4px); }',
    '@layer tokens { :root { --ink: oklch(24% 0.02 260deg); --surface: oklch(98% 0.01 260deg); } }',
    '@layer components {',
    ...Array.makeBy(STRESS.rules, (index) => `  .card-${index} { color: var(--ink); background: var(--surface); display: grid; grid-template-columns: minmax(0, 1fr); padding: --step(2); }`),
    '}',
].join('\n');

// --- [OPERATIONS] ----------------------------------------------------------------------

const lint = <S extends { readonly file: string; readonly code: string }>(sheets: readonly S[], config: (sheet: S) => Config) => Promise.all(Array.map(sheets, (sheet) => stylelint.lint({ code: sheet.code, codeFilename: sheet.file, config: config(sheet) })));

const linted = {
    validate: (runs: readonly LinterResult[]) => Array.every(runs, ({ results }) => results.length === 1 && Array.every(results, ({ invalidOptionWarnings, parseErrors }) => invalidOptionWarnings.length === 0 && parseErrors.length === 0)),
    fingerprint: (runs: readonly LinterResult[]) => Array.flatMap(runs, ({ results }) => Array.flatMap(results, ({ warnings }) => Array.map(warnings, ({ rule, line, column }) => `${rule}:${line}:${column}`))),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/stylelint cold import, preset, and rule latency', () => {
    it('imports each entry in a fresh Node process', async ({ bench }) => {
        const exported = await Promise.all(Array.map(ENTRIES, (specifier) => import(specifier).then((module: Record.ReadonlyRecord<string, unknown>) => Record.keys(module).join(','))));
        await bench.compare(
            ...Array.map(Array.zip(ENTRIES, exported), ([specifier, names]) =>
                BenchmarkCase.sync(bench, `cold import ${specifier}`, {
                    work: () => execFileSync(process.execPath, ['--input-type=module', '--eval', `process.stdout.write(Object.keys(await import(${Formatter.formatJson(specifier)})).join())`], { cwd: import.meta.dirname, encoding: 'utf-8' }),
                    validate: (printed) => printed === names,
                    fingerprint: (printed) => printed,
                }),
            ),
        );
    });

    it('lints repo sheets with the modern preset and each rule alone', async ({ bench }) => {
        const files = Array.filter(
            Array.map(Array.filter(execFileSync('git', ['ls-files', '-z', '--', '*.css'], { cwd: TOP, encoding: 'utf-8' }).split('\0'), String.isNonEmpty), (file) => join(TOP, file)),
            existsSync,
        );
        const sheets = Array.getSomes(
            await Promise.all(
                Array.map(files, async (file) => {
                    const [code, scope] = await Promise.all([readFile(file, 'utf-8'), stylelint.resolveConfig(file, { configFile: REPO_CONFIG })]);
                    return Option.map(Option.fromUndefinedOr(scope), (resolved) => ({ file, code, references: Struct.pick(resolved, ['referenceFiles']) }));
                }),
            ),
        );
        const stress = { file: STRESS.file, code: STRESS_SHEET };
        const { rules = {} } = (await stylelint.resolveConfig(stress.file, { config: modern })) ?? {};
        const named = Array.getSomes(Array.map(plugins, (plugin) => ('ruleName' in plugin ? Option.some(plugin) : Option.fromUndefinedOr(plugin.default))));
        Oracle.verify('every plugin names its rule', named.length === plugins.length);
        Oracle.verify(
            'the modern preset sets every rule',
            Array.every(named, ({ ruleName }) => Predicate.isNotNullish(rules[ruleName])),
        );
        Oracle.verify(
            'the repo config gives sheets reference files',
            Array.some(sheets, ({ references }) => references.referenceFiles !== undefined),
        );
        await bench.compare(
            BenchmarkCase.async(bench, `modern preset over ${sheets.length} repo sheets`, { work: () => lint(sheets, () => modern), ...linted }),
            BenchmarkCase.async(bench, `modern preset with repo reference files over ${sheets.length} repo sheets`, { work: () => lint(sheets, ({ references }) => ({ ...modern, ...references })), ...linted }),
            BenchmarkCase.async(bench, `modern preset over a ${STRESS.rules}-rule sheet`, { work: () => lint([stress], () => modern), ...linted }),
            ...Array.map(named, (plugin) => BenchmarkCase.async(bench, `${plugin.ruleName} over ${sheets.length} repo sheets`, { work: () => lint(sheets, () => ({ plugins: [plugin], rules: Struct.pick(rules, [plugin.ruleName]) })), ...linted })),
        );
    });
});
