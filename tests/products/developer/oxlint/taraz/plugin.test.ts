import { glob, mkdir, mkdtempDisposable, readFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { isToken, type Node, SyntaxKind } from '@typescript/native/ast';
import { API } from '@typescript/native/sync';
import { Effect, Formatter, Schema, Struct } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import manifest from 'oxlint/package.json' with { type: 'json' };
import { expect, it, vi } from 'vitest';
import { Sample } from '#/sample';
import type { testRule } from '#/test-rule';

// --- [VALUES] --------------------------------------------------------------------------

const COMMENTS = /\/\*\d+\*\//gv;
const OXLINT = fileURLToPath(new URL(manifest.bin.oxlint, import.meta.resolve('oxlint/package.json')));

// --- [OPERATIONS] ----------------------------------------------------------------------

const commented = (node: Node): string => (isToken(node) ? node.getFullText() + (node.kind === SyntaxKind.EndOfFile ? '' : ` /*${node.end}*/`) : node.getChildren().map(commented).join(''));
const decodeReport = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.optionalKey(Schema.String), filename: Schema.String })) })));
const filename = (test: Sample['test']) => basename(test.filename ?? 'sample.ts');

const lint = async <A>(batch: readonly Sample[], signal: AbortSignal, collect: (sample: Sample, file: string, codes: readonly (string | undefined)[]) => A, ...flags: readonly string[]) => {
    await using folder = await mkdtempDisposable(join(tmpdir(), 'oxlint-samples-'));
    const files = batch.map((sample, position) => ({ sample, file: join(sample.rule, `${position}-${filename(sample.test)}`) }));
    const rules = [...new Set(batch.map(Struct.get('rule')))];
    const configured = files.flatMap(({ file, sample: { rule, test } }) => (test.options === undefined ? [] : [{ files: [file], rules: { [`${plugin.meta.name}/${rule}`]: ['warn', ...test.options] } }]));
    const overrides = [...rules.map((rule) => ({ files: [`${rule}/**`], rules: { [`${plugin.meta.name}/${rule}`]: 'warn' } })), ...configured];
    await Promise.all(rules.map((rule) => mkdir(join(folder.path, rule))));
    await Promise.all([...files.map(({ file, sample }) => writeFile(join(folder.path, file), sample.test.code)), writeFile(join(folder.path, 'config.json'), Formatter.formatJson({ plugins: [], categories: { correctness: 'off' }, jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], overrides }))]);
    const { stdout } = await Effect.runPromise(runProcess([execPath, OXLINT, '--config=config.json', '--disable-nested-config', '--threads=1', '--format=json', ...flags, '.'], { cwd: folder.path }).pipe(Effect.provide(layer)), { signal });
    const byFile = Map.groupBy(decodeReport(stdout).diagnostics, Struct.get('filename'));
    return await Promise.all(files.map(({ file, sample }) => collect(sample, join(folder.path, file), (byFile.get(file) ?? []).map(Struct.get('code')))));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const suites = vi.hoisted(() => ({ testRule: vi.fn<typeof testRule>() }));
vi.mock(import('#/test-rule'), () => suites);
const paths = await Array.fromAsync(glob('rules/**/*.test.ts', { cwd: import.meta.dirname }));
await Promise.all(paths.map((path) => import(join(import.meta.dirname, path))));

const samples = suites.testRule.mock.calls.flatMap(([rule, cases, { everywhere = false } = {}]) => {
    const ruleSamples = Sample.read(rule, cases);
    return [...ruleSamples, ...(everywhere ? [] : ruleSamples.flatMap(Sample.foreign))];
});

// --- [TESTS] ---------------------------------------------------------------------------

it('reports the same samples in Oxlint', { timeout: 60_000 }, async ({ signal }) => {
    const results = await lint(samples, signal, ({ rule, test }, _, codes) => [rule, test.name, codes]);

    expect(results).toStrictEqual(samples.map(({ rule, test, reports }) => [rule, test.name, Array.from({ length: reports }).fill(`${plugin.meta.name}(${rule})`)]));
});

it('keeps each comment of the code it fixes', { timeout: 60_000 }, async ({ signal }) => {
    using api = new API({ cwd: import.meta.dirname });
    const commentedSamples = samples
        .filter(({ reports }) => reports > 0)
        .map(({ test, ...sample }) => {
            using file = api.createSourceFile(filename(test), test.code);
            return { ...sample, test: { ...test, code: commented(file.sourceFile) } };
        });
    const missing = await lint(
        commentedSamples,
        signal,
        async ({ rule, test }, file) => {
            const text = await readFile(file, 'utf-8');
            return [...new Set(test.code.match(COMMENTS)).difference(new Set(text.match(COMMENTS)))].map((comment) => `${rule} ${test.name}: ${comment}`);
        },
        '--fix-suggestions',
    );

    expect(missing.flat()).toStrictEqual([]);
});
