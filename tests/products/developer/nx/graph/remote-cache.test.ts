import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { toIncomingMessage } from '@effect/platform-node/NodeHttpServerRequest';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { serveRemoteCache } from '@rasm/testing-nx/remote-cache';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Formatter, Function, Latch, Ref } from 'effect';
import { HttpServerResponse } from 'effect/http';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const LEFT = '/v1/cache/left';
const it = Workspace.it.extend('repository', ({ workspace }) => workspace.write({ 'nx.json': '{ "analytics": false }', 'package.json': '{ "name": "repository", "private": true }', '.gitignore': '.cache\nnode_modules\nout\n' }).install(import.meta.resolve('nx/package.json')));

const project = (name: string, command = 'true', dependsOn: readonly object[] = []) => ({
    [`${name}/project.json`]: Formatter.formatJson({ name, targets: { build: { executor: 'nx:run-commands', cache: true, dependsOn, inputs: [{ env: 'ROUND' }], outputs: [`{workspaceRoot}/out/${name}`], options: { command: `mkdir -p out && ${command} && date +%s%N > out/${name}` } } } }),
});
const build = (workspace: Workspace, env: NodeJS.ProcessEnv) => {
    const [file, args, { cwd, env: variables }] = workspace.spawned(execPath, [NX, 'run-many', '-t', 'build'], { env });
    return Effect.map(runProcess([file, ...args], { cwd, env: variables, extendEnv: false }), ({ stdout, stderr }) => `${stdout}${stderr}`);
};
const serveRefusal = Effect.fnUntraced(function* (status: number) {
    const left = yield* Latch.make();
    const uploads = yield* Ref.make(Array.empty<string>());
    const server = yield* serveRemoteCache(
        Effect.fnUntraced(function* (answer, request) {
            yield* request.url === LEFT ? Latch.await(left) : Effect.void;
            yield* request.method === 'PUT' ? Ref.update(uploads, Array.append(request.url)) : Effect.void;
            return yield* request.method === 'GET' || Latch.isOpen(left)
                ? answer
                : Effect.sync(() => {
                      toIncomingMessage(request).socket.once('close', () => {
                          Latch.openUnsafe(left);
                      });
                      return HttpServerResponse.text('refused', { status });
                  });
        }),
    );
    return { ...server, left: Latch.await(left), uploads: Ref.get(uploads) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it('ends a run before the cache server takes its results, which reach it whole after the local cache dropped them', ({ repository }) =>
    Effect.gen(function* () {
        const names = Array.makeBy(24, (index) => `project-${index}`);
        const taking = yield* Latch.make();
        const server = yield* serveRemoteCache((answer, { method }) => (method === 'PUT' ? Latch.whenOpen(taking, answer) : answer));
        const readOutputs = () => names.map((name) => readFileSync(join(repository.root, 'out', name), 'utf-8'));
        repository.write({ 'nx.json': '{ "analytics": false, "maxCacheSize": "1B" }' });
        names.forEach((name) => {
            repository.write(project(name));
        });

        yield* build(repository, server.variables);
        const outputs = readOutputs();
        yield* Latch.open(taking);
        yield* server.holds(names.length);
        yield* build(repository, { ...server.variables, NX_CACHE_DIRECTORY: join(repository.root, '.cache/other/cache'), NX_WORKSPACE_DATA_DIRECTORY: join(repository.root, '.cache/other/data') });

        expect(readOutputs()).toStrictEqual(outputs);
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it('leaves the results of a CI run on the cache server as the run ends', ({ repository }) =>
    Effect.gen(function* () {
        const server = yield* serveRemoteCache(Function.identity);
        repository.write(project('one'));

        yield* build(repository, { ...server.variables, CI: 'true' });

        expect((yield* server.transfers).stored).toHaveLength(1);
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));

it.for([
    { status: 409, CI: undefined, notices: [false, false] },
    { status: 403, CI: undefined, notices: [false, false] },
    { status: 401, CI: undefined, notices: [false, true] },
    { status: 507, CI: 'true', notices: [true, false] },
])('offers a result once to a server answering $status with CI=$CI, telling the refused run and the next one $notices', ({ status, CI, notices }, { repository }) =>
    Effect.gen(function* () {
        const server = yield* serveRefusal(status);
        repository.write(project('one'));

        const firstOutput = yield* build(repository, { ...server.variables, CI, ROUND: '1' });
        yield* server.left;
        const next = yield* build(repository, { ...server.variables, CI, ROUND: '2' });
        yield* server.holds(1);
        const uploads = yield* server.uploads;

        expect({ uploads: uploads.length, results: new Set(uploads).size, notices: [firstOutput, next].map((output) => output.includes('remote cache')) }).toStrictEqual({ uploads: 2, results: 2, notices });
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise),
);

it('ends the uploads of a run at the first failure, which the next run writing results tells alone', ({ repository }) =>
    Effect.gen(function* () {
        const server = yield* serveRefusal(507);
        repository.write({ ...project('one'), ...project('two', `'${execPath}' --input-type=module --eval 'await fetch(process.argv[1])' '${new URL(LEFT, server.variables.NX_SELF_HOSTED_REMOTE_CACHE_SERVER).href}'`, [{ projects: 'one', target: 'build' }]) });

        const outputs = yield* Effect.forEach(['1', '1', '2', '3'], (ROUND) => build(repository, { ...server.variables, ROUND }));
        yield* server.holds(4);

        expect({ uploads: (yield* server.uploads).length, notices: outputs.map((output) => output.includes('507 Insufficient Storage')) }).toStrictEqual({ uploads: 5, notices: [false, false, true, false] });
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
