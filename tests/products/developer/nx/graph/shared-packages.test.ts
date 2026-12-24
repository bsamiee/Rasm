import { hash } from 'node:crypto';
import { globSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { createRequire } from 'node:module';
import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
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

it.for<{ readonly state: string; readonly held: string; readonly kept: Record.ReadonlyRecord<string, string> }>([
    { state: 'as its package holds it', held: 'stock', kept: {} },
    { state: 'patched by an earlier release', held: 'an earlier patch', kept: { '.original': 'stock' } },
])('patches a compiler $state from several checkouts at once, whole whenever another reads it', ({ held, kept }, { workspace, compiler: { installed, artifact, root } }) =>
    Effect.gen(function* () {
        const shared = join(root, installed);
        workspace.write({ [installed]: held, ...Record.mapKeys(kept, (suffix) => `${installed}${suffix}`) });
        const [file, args, { cwd, env }] = workspace.spawned('effect-tsgo', ['patch', '--typescript']);
        const seen = new Set<number | undefined>();
        const read = Effect.sync(() => seen.add(statSync(shared, { throwIfNoEntry: false })?.size)).pipe(Effect.andThen(Effect.yieldNow), Effect.forever);
        yield* Effect.raceFirst(
            Effect.all(
                Array.makeBy(4, () => run([file, ...args], { cwd, env, extendEnv: false })),
                { concurrency: 'unbounded' },
            ),
            read,
        );

        expect({ seen, patched: digest(shared), original: digest(`${shared}.original`), files: readdirSync(dirname(shared)) }).toStrictEqual({
            seen: new Set([held.length, statSync(artifact).size]),
            patched: digest(artifact),
            original: hash('sha256', 'stock'),
            files: ['', '.original'].map((suffix) => `${basename(shared)}${suffix}`),
        });
    }).pipe(Effect.provide(layer), Effect.runPromise),
);
