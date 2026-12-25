import { ok } from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtempDisposable, readFile, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Formatter, Schema } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import { RuleTester } from 'oxlint/plugins-dev';
import { describe, expect, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const PACKAGES = /(?<=\bfrom (?<quote>["']))(?:@?effect(?=["'\/])|node:)/gv;
const IMPORTS = /\bimport (?:type )?(?:\* as )?\{? ?(?<names>[^"'\}]*?) ?\}? from\b/gv;
const DECLARED = /\b(?:class|const|function\*?|interface|let|type|var) (?<name>[\w$]+)/gv;
const NAMES = /(?<![\w"'.])[A-Za-z]\w*(?![\w"':])/gv;
const TOKENS = /"[^"]*"|'[^']*'|`[^`]*`|[\w$]+|[\(\),;\[\]\{\}]/gv;
const GLOBALS = new Set([
    ...Object.getOwnPropertyNames(globalThis).filter((name) => /^(?!Promise$)[A-Z]/v.test(name)),
    'Readonly',
    'ReadonlyArray',
    'ReadonlyMap',
    'ReadonlySet',
    'Worker',
    'console',
    'devicePixelRatio',
    'document',
    'fetch',
    'globalThis',
    'indexedDB',
    'innerWidth',
    'matchMedia',
    'process',
    'screen',
    'scrollY',
    'self',
    'setTimeout',
    'window',
]);
const OXLINT = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));
const PLUGIN = fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'));
const registry = new Map<string, readonly Sample[]>();
const runs = new Map<string, ReturnType<typeof lint>>();

// --- [TYPES] ---------------------------------------------------------------------------

type Sample = { readonly rule: string; readonly reports: number; readonly test: Omit<RuleTester.ValidTestCase, 'after' | 'before'> & { readonly name: string } };

const Report = Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.optionalKey(Schema.String), message: Schema.String, filename: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lint = async (samples: readonly Sample[], flags: readonly string[]): Promise<ReadonlyMap<Sample, { readonly codes: readonly (string | undefined)[]; readonly text: string }>> => {
    await using folder = await mkdtempDisposable(join(tmpdir(), 'oxlint-samples-'));
    const files = samples.map((sample, position) => ({ sample, file: `${position}-${basename(sample.test.filename ?? 'sample.ts')}` }));
    const overrides = files.map(
        ({
            file,
            sample: {
                rule,
                test: { options = [] },
            },
        }) => ({ files: [`**/${file}`], rules: { [`taraz/${rule}`]: ['warn', ...options] } }),
    );
    await Promise.all([...files.map(({ file, sample }) => writeFile(join(folder.path, file), sample.test.code)), writeFile(join(folder.path, 'config.json'), Formatter.formatJson({ plugins: [], categories: { correctness: 'off' }, jsPlugins: [PLUGIN], overrides }))]);
    const { promise, resolve } = Promise.withResolvers<string>();
    execFile(process.execPath, [OXLINT, '--config', join(folder.path, 'config.json'), '--disable-nested-config', '--threads=1', '--format=json', ...flags, folder.path], { maxBuffer: Infinity }, (_error, stdout) => {
        resolve(stdout);
    });
    const found = Map.groupBy(Schema.decodeSync(Report)(await promise).diagnostics, ({ filename }) => basename(filename));
    return new Map(await Promise.all(files.map(async ({ file, sample }) => [sample, { codes: (found.get(file) ?? []).map(({ code }) => code), text: await readFile(join(folder.path, file), 'utf-8') }] as const)));
};

const renamed = ({ rule, test }: Sample): readonly Sample[] => {
    const { name, code } = test;
    const bound = new Set([...code.matchAll(IMPORTS).flatMap(({ groups }) => (groups?.['names'] ?? '').split(/[\s,]+/v)), ...code.matchAll(DECLARED).map(({ groups }) => groups?.['name'] ?? '')]);
    const globals = new Set(code.match(NAMES)).intersection(GLOBALS).difference(bound);
    const variants = [
        { name: `${name}, from another package`, code: code.replaceAll(PACKAGES, 'other/') },
        { name: `${name}, over names the module binds`, code: globals.size > 0 ? `import { ${[...globals].join(', ')} } from 'host'; ${code}` : code },
    ];
    return variants.filter((variant) => variant.code !== code).map((variant) => ({ rule, reports: 0, test: { ...test, ...variant } }));
};

const commented = ({ test, ...sample }: Sample): Sample => ({ ...sample, test: { ...test, code: test.code.replaceAll(TOKENS, (token, position: number) => `${token}/*${position}*/`) } });

const testRule = (name: string, cases: RuleTester.TestCases, { everywhere = false }: { readonly everywhere?: boolean } = {}): void => {
    const rule = plugin.rules[name];
    ok(rule !== undefined, `Rule ${name} is not registered`);
    tester.run(name, rule, cases);
    const accepted = cases.valid.map((given): Sample => {
        const test = typeof given === 'string' ? { code: given } : given;
        return { rule: name, reports: 0, test: { ...test, name: test.name ?? test.code } };
    });
    const rejected = cases.invalid.map(({ errors, output: _output, ...test }): Sample => ({ rule: name, reports: typeof errors === 'number' ? errors : errors.length, test: { ...test, name: test.name ?? test.code } }));
    const foreign = everywhere ? [] : rejected.filter(({ reports }) => reports === 1).flatMap(renamed);
    const samples = [...accepted, ...rejected, ...foreign];
    registry.set(name, samples);
    if (foreign.length > 0) {
        tester.run(`${name} over names of other modules`, rule, { valid: foreign.map(({ test }) => test), invalid: [] });
    }
    describe(name, () => {
        it('reports the same samples in the linter', async () => {
            const found = await runs.getOrInsertComputed('report', () => lint([...registry.values()].flat(), []));

            expect(Object.fromEntries(samples.map((sample) => [sample.test.name, found.get(sample)?.codes]))).toStrictEqual(Object.fromEntries(samples.map(({ test, reports }) => [test.name, Array.from({ length: reports }).fill(`taraz(${name})`)])));
        });

        it('keeps each comment of the code it fixes', async () => {
            const fixed = await runs.getOrInsertComputed('fix', () =>
                lint(
                    [...registry.values()].flatMap((held) => held.filter(({ reports }) => reports > 0).map(commented)),
                    ['--fix-suggestions'],
                ),
            );
            const lost = [...fixed].filter(([sample]) => sample.rule === name).flatMap(([{ test }, { text }]) => [...new Set(test.code.match(/\/\*\d+\*\//gv)).difference(new Set(text.match(/\/\*\d+\*\//gv)))].map((comment) => `${test.name}: ${comment}`));

            expect(lost).toStrictEqual([]);
        });
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

RuleTester.describe = (name, cases) => {
    describe(name, cases);
};
RuleTester.it = it;

const tester = new RuleTester({ languageOptions: { sourceType: 'module', env: { builtin: true }, parserOptions: { lang: 'ts' } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { testRule };
