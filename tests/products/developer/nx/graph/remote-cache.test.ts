import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { toIncomingMessage } from '@effect/platform-node/NodeHttpServerRequest';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { serveRemoteCache } from '@rasm/testing-nx/remote-cache';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Fiber, Formatter, Latch, Option, Record } from 'effect';
import { HttpServerResponse } from 'effect/http';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const SETTINGS = { 'nx.json': '{ "analytics": false }', 'package.json': '{ "name": "repository", "private": true }', '.gitignore': '.cache\nnode_modules\nout\n*.signal\n' };
const REFUSAL = /507 Insufficient Storage/gv;
const it = Workspace.it.extend('repository', ({ workspace }) => workspace.write(SETTINGS).install(import.meta.resolve('nx/package.json')));

const projects = (commands: Record.ReadonlyRecord<string, { readonly command: string; readonly dependsOn?: readonly object[] }>) =>
    Record.mapEntries(commands, ({ command, dependsOn = [] }, name) => [
        `${name}/project.json`,
        Formatter.formatJson({ name, targets: { build: { executor: 'nx:run-commands', cache: true, dependsOn, inputs: [{ env: 'ROUND' }], outputs: [`{workspaceRoot}/out/${name}`], options: { command: `mkdir -p out && ${command} && date +%s%N > out/${name}` } } } }),
    ]);
const build = (workspace: Workspace, env: NodeJS.ProcessEnv) => {
    const [file, args, { cwd, env: variables }] = workspace.spawned(execPath, [NX, 'run-many', '-t', 'build'], { env });
    return Effect.map(run([file, ...args], { cwd, env: variables, extendEnv: false }), ({ stdout, stderr }) => `${stdout}${stderr}`);
};
const built = (workspace: Workspace, ...names: readonly string[]) => names.map((name) => readFileSync(join(workspace.root, 'out', name), 'utf-8'));
const refused = HttpServerResponse.text('storage is full', { status: 507 });

// --- [TESTS] ---------------------------------------------------------------------------

it('ends a run while its results still wait for the cache server, which holds every one of them after', ({ repository }) =>
    Effect.gen(function* () {
        const taking = yield* Latch.make();
        const server = yield* serveRemoteCache((answer, { method }) => (method === 'PUT' ? Effect.andThen(Latch.await(taking), answer) : answer));
        repository.write(projects({ one: { command: 'true' }, two: { command: 'true' } }));

        yield* build(repository, server.variables);
        const written = built(repository, 'one', 'two');
        const taken = (yield* server.transfers).stored.length;
        yield* Latch.open(taking);
        yield* server.holds(2);
        yield* build(repository, { ...server.variables, NX_CACHE_DIRECTORY: join(repository.root, '.cache/other/cache'), NX_WORKSPACE_DATA_DIRECTORY: join(repository.root, '.cache/other/data') });

        expect({ taken, served: (yield* server.transfers).served.length, read: built(repository, 'one', 'two') }).toStrictEqual({ taken: 0, served: 2, read: written });
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('holds a run in CI until the cache server took its results, as a runner stops what a job leaves behind', ({ repository }) =>
    Effect.gen(function* () {
        const asked = yield* Latch.make();
        const taking = yield* Latch.make();
        const server = yield* serveRemoteCache((answer, { method }) => (method === 'PUT' ? Latch.open(asked).pipe(Effect.andThen(Latch.await(taking)), Effect.andThen(answer)) : answer));
        repository.write(projects({ one: { command: 'true' }, two: { command: 'true' } }));

        const running = yield* Effect.forkChild(build(repository, { ...server.variables, CI: 'true' }));
        yield* Effect.race(Latch.await(asked), Fiber.join(running));
        const ended = yield* Fiber.await(running).pipe(Effect.timeoutOption('2 seconds'));
        yield* Latch.open(taking);
        yield* Fiber.join(running);

        expect({ ended: Option.isSome(ended), taken: (yield* server.transfers).stored.length }).toStrictEqual({ ended: false, taken: 2 });
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('asks a cache server once after it refuses a result, and tells the reason to the next run alone', ({ repository }) =>
    Effect.gen(function* () {
        const left = join(repository.root, 'left.signal');
        const requests = { refused: 0 };
        const server = yield* serveRemoteCache((answer, request) =>
            request.method === 'PUT' && !existsSync(left)
                ? Effect.sync(() => {
                      requests.refused += 1;
                      toIncomingMessage(request).socket.once('close', () => writeFileSync(left, ''));
                      return refused;
                  })
                : answer,
        );
        repository.write(projects({ one: { command: 'true' }, two: { command: 'until [ -e left.signal ]; do sleep 0.05; done', dependsOn: [{ projects: ['one'], target: 'build' }] } }));

        const runs = yield* Effect.forEach(['1', '2', '3'], (ROUND) => build(repository, { ...server.variables, ROUND }));

        expect({ ...requests, told: runs.map((output) => [...output.matchAll(REFUSAL)].length), taken: (yield* server.transfers).stored.length > 0 }).toStrictEqual({ refused: 1, told: [0, 1, 0], taken: true });
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
