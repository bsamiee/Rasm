import { execFile } from 'node:child_process';
import { glob, mkdir, mkdtempDisposable, readFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Formatter, Schema } from 'effect';
import { expect, it, vi } from 'vitest';
import { Sample } from '#/sample';
import type { testRule } from '#/test-rule';

// --- [VALUES] --------------------------------------------------------------------------

const TOKENS = /"[^"]*"|'[^']*'|`[^`]*`|[\w$]+|[\(\),;\[\]\{\}]/gv;
const COMMENTS = /\/\*\d+\*\//gv;
const OXLINT = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));

// --- [TYPES] ---------------------------------------------------------------------------

const Report = Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.optionalKey(Schema.String), filename: Schema.String })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const suites = vi.hoisted((): Parameters<typeof testRule>[] => []);
vi.mock(import('#/test-rule'), () => ({
    testRule: (...suite: Parameters<typeof testRule>) => {
        suites.push(suite);
    },
}));
const paths = await Array.fromAsync(glob('rules/**/*.test.ts', { cwd: import.meta.dirname }));
await Promise.all(paths.map((path) => import(join(import.meta.dirname, path))));

const samples = suites.flatMap(([rule, cases, { everywhere = false } = {}]) => {
    const written = Sample.read(rule, cases);
    return [...written, ...(everywhere ? [] : written.flatMap(Sample.foreign))];
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const lint = async (given: readonly Sample[], flags: readonly string[]) => {
    await using folder = await mkdtempDisposable(join(tmpdir(), 'oxlint-samples-'));
    const files = given.map((sample, position) => ({ sample, file: join(sample.rule, `${position}-${basename(sample.test.filename ?? 'sample.ts')}`) }));
    const rules = [...new Set(given.map(({ rule }) => rule))];
    const configured = files.flatMap(({ file, sample: { rule, test } }) => (test.options === undefined ? [] : [{ files: [file], rules: { [`taraz/${rule}`]: ['warn', ...test.options] } }]));
    const overrides = [...rules.map((rule) => ({ files: [`${rule}/**`], rules: { [`taraz/${rule}`]: 'warn' } })), ...configured];
    await Promise.all(rules.map((rule) => mkdir(join(folder.path, rule))));
    await Promise.all([...files.map(({ file, sample }) => writeFile(join(folder.path, file), sample.test.code)), writeFile(join(folder.path, 'config.json'), Formatter.formatJson({ plugins: [], categories: { correctness: 'off' }, jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], overrides }))]);
    const { promise, resolve } = Promise.withResolvers<string>();
    execFile(process.execPath, [OXLINT, '--config=config.json', '--disable-nested-config', '--threads=1', '--format=json', ...flags, '.'], { cwd: folder.path, maxBuffer: Infinity }, (_error, stdout) => {
        resolve(stdout);
    });
    const found = Map.groupBy(Schema.decodeSync(Report)(await promise).diagnostics, ({ filename }) => filename);
    return await Promise.all(files.map(async ({ file, sample }) => ({ sample, codes: (found.get(file) ?? []).map(({ code }) => code), text: await readFile(join(folder.path, file), 'utf-8') })));
};

const reported = (given: Sample, codes: readonly unknown[]) => [`${given.rule} ${given.test.name}`, codes] as const;

// --- [TESTS] ---------------------------------------------------------------------------

it('reports the same samples in Oxlint', { timeout: 60_000 }, async () => {
    const found = await lint(samples, []);

    expect(Object.fromEntries(found.map(({ sample, codes }) => reported(sample, codes)))).toStrictEqual(Object.fromEntries(samples.map((sample) => reported(sample, Array.from({ length: sample.reports }).fill(`taraz(${sample.rule})`)))));
});

it('keeps each comment of the code it fixes', { timeout: 60_000 }, async () => {
    const commented = samples.filter(({ reports }) => reports > 0).map(({ test, ...sample }) => ({ ...sample, test: { ...test, code: test.code.replaceAll(TOKENS, (token, position: number) => `${token}/*${position}*/`) } }));
    const fixed = await lint(commented, ['--fix-suggestions']);

    expect(fixed.flatMap(({ sample: { rule, test }, text }) => [...new Set(test.code.match(COMMENTS)).difference(new Set(text.match(COMMENTS)))].map((comment) => `${rule} ${test.name}: ${comment}`))).toStrictEqual([]);
});
