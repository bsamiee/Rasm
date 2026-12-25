import { hash } from 'node:crypto';
import { globSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { createRequire } from 'node:module';
import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Formatter, Record } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const PATCHER = import.meta.resolve('@effect/tsgo/package.json');
const it = Workspace.it.extend('compiler', ({ workspace }) => {
    const artifacts = join(dirname(createRequire(PATCHER).resolve(`@effect/tsgo-${platform}-${arch}/package.json`)), 'artifacts/typescript');
    const [artifact = ''] = globSync('*/tsc{,.exe}', { cwd: artifacts });
    const name = `@typescript/typescript-${platform}-${arch}`;
    const packages = Record.fromIterableWith(['typescript', name], (installed) => [`node_modules/${installed}/package.json`, Formatter.formatJson({ name: installed, version: dirname(artifact) })]);
    return { installed: join('node_modules', name, 'lib', basename(artifact)), artifact: join(artifacts, artifact), root: workspace.write({ 'package.json': '{ "name": "repository", "private": true }', ...packages }).install(PATCHER).root };
});

const digest = (path: string) => hash('sha256', readFileSync(path));

// --- [TESTS] ---------------------------------------------------------------------------

it.for<{ readonly state: string; readonly content: string; readonly siblingFiles: Record.ReadonlyRecord<string, string> }>([
    { state: 'as its package holds it', content: 'stock', siblingFiles: {} },
    { state: 'patched by an earlier release', content: 'an earlier patch', siblingFiles: { '.original': 'stock' } },
])('patches a compiler $state from several checkouts at once, whole whenever another reads it', ({ content, siblingFiles }, { workspace, compiler: { installed, artifact, root } }) =>
    Effect.gen(function* () {
        const shared = join(root, installed);
        workspace.write({ [installed]: content, ...Record.mapKeys(siblingFiles, (suffix) => `${installed}${suffix}`) });
        const [file, args, { cwd, env }] = workspace.spawned('effect-tsgo', ['patch', '--typescript']);
        const observedSizes = new Set<number | undefined>();
        const read = Effect.sync(() => observedSizes.add(statSync(shared, { throwIfNoEntry: false })?.size)).pipe(Effect.andThen(Effect.yieldNow), Effect.forever);
        yield* Effect.raceFirst(
            Effect.all(
                Array.makeBy(4, () => runProcess([file, ...args], { cwd, env, extendEnv: false })),
                { concurrency: 'unbounded' },
            ),
            read,
        );

        expect({ observedSizes, patched: digest(shared), original: digest(`${shared}.original`), files: readdirSync(dirname(shared)) }).toStrictEqual({
            observedSizes: new Set([content.length, statSync(artifact).size]),
            patched: digest(artifact),
            original: hash('sha256', 'stock'),
            files: ['', '.original'].map((suffix) => `${basename(shared)}${suffix}`),
        });
    }).pipe(Effect.provide(layer), Effect.runPromise),
);

it('runs the rules of a plugin the workspace installs, which the store holding Nx does not link to it', ({ workspace }) =>
    Effect.gen(function* () {
        const rule = 'module.exports = { default: { name: "named", implementation: () => ({ severity: "low", details: { type: "files-list", violations: [{ file: "package.json", message: "seen by the rule" }] } }) } };';
        workspace
            .write({ 'package.json': '{ "name": "repository", "private": true }', 'nx.json': '{ "analytics": false, "conformance": { "rules": [{ "rule": "./rule.js", "options": {} }] } }', 'rule.js': rule, 'schema.json': '{ "type": "object" }' })
            .install(import.meta.resolve('nx/package.json'), import.meta.resolve('@nx/conformance/package.json'));
        const [file, args, { cwd, env }] = workspace.spawned('nx', ['conformance:check']);
        const { stdout, stderr } = yield* Effect.catchTag(runProcess([file, ...args], { cwd, env, extendEnv: false }), 'ProcessError', Effect.succeed);

        expect(`${stdout}${stderr}`).toContain('seen by the rule');
    }).pipe(Effect.provide(layer), Effect.runPromise));
