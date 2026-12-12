import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Array, Formatter, Option, Record } from 'effect';
import stylelint, { type Plugin } from 'stylelint';
import { Bench } from 'tinybench';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOP = resolve(import.meta.dirname, '../../../..');

// --- [OPERATIONS] ----------------------------------------------------------------------

const ruleSetting = (ruleName: string): unknown => (ruleName === 'rasm/shadow-dom-units' ? [{ '/^(font|font-size|line-height)$/i': ['px'] }, { isolated: { '/.*/': ['rem', 'rlh'] } }] : true);

const measureColdImportMs = (specifier: string): number => Number(execFileSync(process.execPath, ['--input-type=module', '-e', `const start = performance.now(); await import(${Formatter.formatJson(specifier)}); process.stdout.write((performance.now() - start).toFixed(2));`], { cwd: TOP, encoding: 'utf-8' }).trim());

// --- [COMPOSITION] ---------------------------------------------------------------------

const coldPluginMs = measureColdImportMs('@rasm/stylelint');
const coldThemeLoaderMs = measureColdImportMs('@rasm/stylelint/theme-loader');
const loaded: { readonly default: readonly Plugin[] } = await import('@rasm/stylelint');
const loadedPlugins = loaded.default;

const repoSheets = execFileSync('git', ['ls-files', '-z', '--', '*.css'], { cwd: TOP, encoding: 'utf-8' })
    .split('\0')
    .filter((file) => file.length > 0)
    .map((file) => join(TOP, file))
    .filter(existsSync)
    .map((file) => ({
        file,
        owner: findPackageJSON(pathToFileURL(file)) ?? file,
        code: readFileSync(file, 'utf-8'),
    }));

const sheetsByOwner = Array.groupBy(repoSheets, ({ owner }) => owner);

const stressSheet = [
    '@layer tokens, components;',
    '@custom-media --wide (width >= 48rem);',
    '@property --progress { syntax: "<number>"; inherits: false; initial-value: 0; }',
    '@function --step(--n <number>) returns <length> { result: calc(var(--n) * 4px); }',
    '@layer tokens { :root { --ink: oklch(24% 0.02 260deg); --surface: oklch(98% 0.01 260deg); } }',
    '@layer components {',
    ...Array.makeBy(500, (index) => `  .card-${index} { color: var(--ink); background: var(--surface); display: grid; grid-template-columns: minmax(0, 1fr); padding: --step(2); }`),
    '}',
].join('\n');

const ruleEntries = loadedPlugins.flatMap((plugin) => Option.toArray('ruleName' in plugin ? Option.some(plugin.ruleName) : Option.map(Option.fromUndefinedOr(plugin.default), ({ ruleName }) => ruleName)).map((name) => ({ plugin, name })));
const allRules = Record.fromEntries(ruleEntries.map(({ name }) => [name, ruleSetting(name)] as const));

const bench = new Bench({ time: 500, warmupIterations: 2 });

bench.add(`all 12 rules (${repoSheets.length} repo CSS files)`, () =>
    Promise.all(
        repoSheets.map(({ code, file }) =>
            stylelint.lint({
                code,
                codeFilename: file,
                config: { plugins: [...loadedPlugins], rules: allRules },
            }),
        ),
    ),
);

bench.add(`all 12 rules + sibling referenceFiles (${repoSheets.length} repo CSS files)`, () =>
    Promise.all(
        repoSheets.map(({ code, file, owner }) =>
            stylelint.lint({
                code,
                codeFilename: file,
                config: {
                    plugins: [...loadedPlugins],
                    referenceFiles: (sheetsByOwner[owner] ?? []).filter((other) => other.file !== file).map((other) => other.file),
                    rules: allRules,
                },
            }),
        ),
    ),
);

bench.add('all 12 rules (synthetic 500-rule stress sheet)', () =>
    stylelint.lint({
        code: stressSheet,
        config: { plugins: [...loadedPlugins], rules: allRules },
    }),
);

ruleEntries.forEach(({ plugin, name }) => {
    bench.add(`rule: ${name} (${repoSheets.length} repo CSS files)`, () =>
        Promise.all(
            repoSheets.map(({ code, file }) =>
                stylelint.lint({
                    code,
                    codeFilename: file,
                    config: { plugins: [plugin], rules: { [name]: ruleSetting(name) } },
                }),
            ),
        ),
    );
});

await bench.run();

const rows = bench.tasks.map((task) =>
    task.result.state === 'completed'
        ? {
              task: task.name,
              medianMs: Number(task.result.latency.p50.toFixed(3)),
              meanMs: Number(task.result.latency.mean.toFixed(3)),
              p99Ms: Number(task.result.latency.p99.toFixed(3)),
              opsPerSec: Number(task.result.throughput.mean.toFixed(1)),
          }
        : { task: task.name, state: task.result.state },
);
process.stdout.write(`True cold start (subprocess) import('@rasm/stylelint'): ${coldPluginMs.toFixed(2)} ms\n`);
process.stdout.write(`True cold start (subprocess) import('@rasm/stylelint/theme-loader'): ${coldThemeLoaderMs.toFixed(2)} ms\n`);
process.stdout.write(`Repo CSS files benchmarked: ${repoSheets.length}\n`);
process.stdout.write(`${Formatter.formatJson(rows)}\n`);
