import { fork } from 'node:child_process';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { basename, join } from 'node:path';
import { platform } from 'node:process';
import { finished } from 'node:stream/promises';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { provideScoped } from '@rasm/testing/provide-scoped';
import { Array, Cause, Effect, Function, RcMap, type Record, Schema, Scope, Semaphore } from 'effect';
import type { TestProject } from 'vitest/node';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly nxTools?: { readonly folder: string; readonly turns: string; readonly variables: Record.ReadonlyRecord<string, string> };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFolder = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.Unknown]));

const lease = Effect.fnUntraced(function* (...args: readonly string[]) {
    const { ended, holder } = yield* Effect.acquireRelease(
        Effect.sync(() => {
            const child = fork(new URL('lease.ts', import.meta.url), args, { detached: true, stdio: ['ignore', 'ignore', 'inherit', 'ipc'] });
            return { ended: once(child, 'exit'), holder: child };
        }),
        ({ ended: exit, holder: child }) => {
            child.disconnect();
            return Effect.flatMap(
                Effect.promise(() => exit),
                (status) => (status[0] === 0 ? Effect.void : Effect.die(new Cause.UnknownError(status, 'lease'))),
            );
        },
    );
    const [folder] = yield* Effect.flatMap(
        Effect.promise((signal) => Promise.race([once(holder, 'message', { signal }), ended])),
        decodeFolder,
    );
    return folder;
});

const serveTurns = Effect.fnUntraced(function* (count: number, address: string) {
    const [free, services] = yield* Effect.all([Semaphore.make(count), Effect.context<never>()]);
    const server = createServer((socket) => {
        const turn = Effect.promise((signal) => {
            socket.write('.');
            return finished(socket, { signal }).catch(Function.constVoid);
        });
        socket.on('error', Function.constVoid);
        Effect.runForkWith(services)(free.withPermit(turn));
    });
    yield* Effect.acquireRelease(
        Effect.promise((signal) => once(server.listen(address), 'listening', { signal })),
        () => Effect.promise((signal) => once(server.close(), 'close', { signal })),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const [runs, compilers] = Effect.all([
    RcMap.make({
        lookup: Effect.fnUntraced(function* (workers: number) {
            const folder = yield* lease();
            const turns = platform === 'win32' ? join(String.raw`\\.\pipe`, basename(folder)) : join(folder, 'turns');
            yield* serveTurns(workers, turns);
            return { folder, turns, variables: { NUGET_PACKAGES: join(folder, 'nuget'), NUGET_SCRATCH: join(folder, 'scratch'), NUGET_HTTP_CACHE_PATH: join(folder, 'http'), UV_CACHE_DIR: join(folder, 'uv') } };
        }),
    }),
    RcMap.make({
        lookup: Effect.fnUntraced(function* (folder: string) {
            const project = join(folder, 'Compiler.csproj');
            const pipe = `${basename(folder)}.roslyn`;
            yield* Effect.promise((signal) => writeFile(project, '<Project Sdk="Microsoft.NET.Sdk" />', { signal }));
            const { stdout } = yield* runProcess(['dotnet', 'msbuild', project, '-getProperty:RoslynTargetsPath'], { cwd: folder, env: { TMPDIR: folder } });
            yield* lease('--remove', join('/tmp', pipe), '--', 'dotnet', join(stdout.trim(), 'bincore', 'VBCSCompiler.dll'), `-pipename:${pipe}`);
            return { MSBUILDDISABLENODEREUSE: '1', SharedCompilationId: pipe, UseSharedCompilation: 'true' };
        }, Effect.provide(layer)),
    }),
]).pipe(Scope.provide(Scope.makeUnsafe()), Effect.runSync);

const shareTools = Object.assign(
    <E>(...started: readonly ((folder: string) => Effect.Effect<Record.ReadonlyRecord<string, string>, E, Scope.Scope>)[]) =>
        (project: TestProject) => {
            Object.assign(project.config, { maxConcurrency: Number.POSITIVE_INFINITY });
            const tools = Effect.gen(function* () {
                const { folder, turns, variables } = yield* RcMap.get(runs, project.vitest.config.maxWorkers);
                const ownVariables = yield* Effect.forEach(started, (start) => start(folder));
                return { folder, turns, variables: Array.reduce(ownVariables, variables, (all, own) => ({ ...all, ...own })) };
            });
            return provideScoped('nxTools', tools)(project);
        },
    { dotnet: (folder: string) => RcMap.get(compilers, folder) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { shareTools };
