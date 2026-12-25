import { ok } from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtempDisposable, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Formatter, Schema } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import { RuleTester } from 'oxlint/plugins-dev';
import { describe, expect, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const EFFECT = /(?<=\bfrom (?<quote>["']))@?effect(?=["'\/])/gv;
const IMPORTS = /\bimport (?:type )?(?:\* as )?\{? ?(?<names>[^"'\}]*?) ?\}? from\b/gv;
const GLOBALS = /(?<![\w"'.])(?:Error|Infinity|Math|Object|Readonly|Reflect|RegExp|URL|WebSocket|Worker|console|fetch|globalThis|process|window)(?![\w"':])/gv;
const OXLINT = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));
const PLUGIN = fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'));

// --- [TYPES] ---------------------------------------------------------------------------

const Report = Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.optionalKey(Schema.String), message: Schema.String, filename: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lint = async (rule: string, samples: readonly { readonly code: string; readonly filename?: string; readonly options?: readonly unknown[] }[]): Promise<readonly number[]> => {
    await using folder = await mkdtempDisposable(join(tmpdir(), 'oxlint-samples-'));
    const files = samples.map(({ filename = 'sample.ts' }, position) => `${position}-${basename(filename)}`);
    const overrides = samples.flatMap(({ options }, position) => (options === undefined ? [] : [{ files: [`**/${files[position] ?? ''}`], rules: { [`taraz/${rule}`]: ['warn', ...options] } }]));
    await Promise.all([...samples.map(({ code }, position) => writeFile(join(folder.path, files[position] ?? ''), code)), writeFile(join(folder.path, 'config.json'), Formatter.formatJson({ plugins: [], categories: { correctness: 'off' }, jsPlugins: [PLUGIN], rules: { [`taraz/${rule}`]: 'warn' }, overrides }))]);
    const { promise, resolve } = Promise.withResolvers<string>();
    execFile(process.execPath, [OXLINT, '--config', join(folder.path, 'config.json'), '--disable-nested-config', '--threads=1', '--format=json', folder.path], { maxBuffer: Infinity }, (_error, stdout) => {
        resolve(stdout);
    });
    const { diagnostics } = Schema.decodeSync(Report)(await promise);
    const failed = diagnostics.filter(({ code }) => code !== `taraz(${rule})`);

    expect(failed.map(({ message }) => message)).toStrictEqual([]);

    const counts = Map.groupBy(diagnostics, ({ filename }) => basename(filename));
    return files.map((file) => counts.get(file)?.length ?? 0);
};

const testRule = (name: string, cases: RuleTester.TestCases, { everywhere = false }: { readonly everywhere?: boolean } = {}): void => {
    const rule = plugin.rules[name];
    ok(rule !== undefined, `Rule ${name} is not registered`);
    tester.run(name, rule, cases);
    const foreign = cases.invalid.flatMap(({ name: title = '', code, errors, ...sample }) => {
        const imported = new Set(code.matchAll(IMPORTS).flatMap(({ groups }) => (groups?.['names'] ?? '').split(/[\s,]+/v)));
        const globals = new Set(code.match(GLOBALS)).difference(imported);
        const variants = [
            { title: `${title}, from another package`, code: code.replaceAll(EFFECT, 'other') },
            { title: `${title}, over names the module binds`, code: `import { ${[...globals].join(', ')} } from 'host'; ${code}` },
        ];
        return (Array.isArray(errors) && errors.length > 1) || everywhere
            ? []
            : variants.filter((variant, position) => (position === 0 ? variant.code !== code : globals.size > 0)).map((variant) => ({ ...('options' in sample && { options: sample.options }), ...('filename' in sample && { filename: sample.filename }), name: variant.title, code: variant.code }));
    });
    if (foreign.length > 0) {
        tester.run(`${name} over names of other modules`, rule, { valid: foreign, invalid: [] });
    }
    describe(name, () => {
        it('reports the same samples in the linter', async () => {
            const samples = [...[...cases.valid, ...foreign].map((sample) => ({ ...(typeof sample === 'string' ? { code: sample } : sample), reports: 0 })), ...cases.invalid.map((sample) => ({ ...sample, reports: typeof sample.errors === 'number' ? sample.errors : sample.errors.length }))].map(
                ({ name: title, ...sample }) => ({ ...sample, name: title ?? sample.code }),
            );
            const counts = await lint(name, samples);

            expect(Object.fromEntries(samples.map((sample, position) => [sample.name, counts[position]]))).toStrictEqual(Object.fromEntries(samples.map((sample) => [sample.name, sample.reports])));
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
