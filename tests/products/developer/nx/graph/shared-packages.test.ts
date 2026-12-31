import { hash } from 'node:crypto';
import { globSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { createRequire } from 'node:module';
import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Formatter, Record } from 'effect';
import { expect } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const PATCHER = import.meta.resolve('@effect/tsgo/package.json');

// --- [OPERATIONS] ----------------------------------------------------------------------

const digest = (path: string) => hash('sha256', readFileSync(path));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = Workspace.it.extend('compiler', ({ workspace }) => {
    const artifacts = join(dirname(createRequire(PATCHER).resolve(`@effect/tsgo-${platform}-${arch}/package.json`)), 'artifacts/typescript');
    const [artifact = ''] = globSync('*/tsc{,.exe}', { cwd: artifacts });
    const name = `@typescript/typescript-${platform}-${arch}`;
    const packages = Record.fromIterableWith(['typescript', name], (installed) => [`node_modules/${installed}/package.json`, Formatter.formatJson({ name: installed, version: dirname(artifact) })]);
    return { installed: join('node_modules', name, 'lib', basename(artifact)), artifact: join(artifacts, artifact), root: workspace.write({ 'package.json': '{ "name": "repository", "private": true }', ...packages }).install(PATCHER).root };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.for<{ readonly state: string; readonly content: string; readonly siblingFiles: Record.ReadonlyRecord<string, string> }>([
    { state: 'as its package holds it', content: 'stock', siblingFiles: {} },
    { state: 'patched by an earlier release', content: 'an earlier patch', siblingFiles: { '.original': 'stock' } },
])('patches a compiler $state from several checkouts at once, whole whenever another reads it', ({ content, siblingFiles }, { workspace, compiler: { installed, artifact, root } }) =>
    Effect.gen(function* () {
        const shared = join(root, installed);
        workspace.write({ [installed]: content, ...Record.mapKeys(siblingFiles, (suffix) => `${installed}${suffix}`) });
        const observedSizes = new Set<number | undefined>();
        const read = Effect.forever(Effect.sync(() => observedSizes.add(statSync(shared, { throwIfNoEntry: false })?.size)));
        yield* workspace.runEffect('effect-tsgo', ['patch', '--typescript']).pipe(Effect.replicateEffect(4, { concurrency: 'unbounded', discard: true }), Effect.raceFirst(read));

        expect({ observedSizes, patched: digest(shared), original: digest(`${shared}.original`), files: readdirSync(dirname(shared)) }).toStrictEqual({
            observedSizes: new Set([content.length, statSync(artifact).size]),
            patched: digest(artifact),
            original: hash('sha256', 'stock'),
            files: ['', '.original'].map((suffix) => `${basename(shared)}${suffix}`),
        });
    }).pipe(Effect.provide(layer), Effect.runPromise),
);

it('runs the rules of a plugin the workspace installs, which the store holding Nx does not link to it', async ({ workspace }) => {
    const rule = 'module.exports = { default: { name: "named", implementation: () => ({ severity: "low", details: { type: "files-list", violations: [{ file: "package.json", message: "seen by the rule" }] } }) } };';
    workspace
        .write({ 'package.json': '{ "name": "repository", "private": true }', 'nx.json': '{ "analytics": false, "conformance": { "rules": [{ "rule": "./rule.js", "options": {} }] } }', 'rule.js': rule, 'schema.json': '{ "type": "object" }' })
        .install(import.meta.resolve('nx/package.json'), import.meta.resolve('@nx/conformance/package.json'));
    const { stdout, stderr } = await workspace.run('nx', ['conformance:check'], { accepts: (result) => result.hasExitCode(1) });

    expect(`${stdout}${stderr}`).toContain('seen by the rule');
});
