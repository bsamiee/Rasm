import { spawnSync } from 'node:child_process';
import { mkdtempDisposableSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { FileLock } from '@nx/devkit/internal';
import { NxRuntime } from '@rasm/nx/runtime';
import { Array, Effect, Fiber, Formatter, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { assert, describe, expect, it, vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const TASKS = 12;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAnswer = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ idle: Schema.Array(Schema.Int), running: Schema.Array(Schema.Int), after: Schema.Array(Schema.Int), reasons: Schema.Array(Schema.String) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const run = (program: string) =>
    spawnSync(
        execPath,
        [
            '--input-type=module',
            '--eval',
            `import { Deferred, Effect, Stream, TxDeferred } from ${Formatter.formatJson(import.meta.resolve('effect'))};
import { ExecutorCommand } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/executor-command'))};
import { NxRuntime } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/runtime'))};
${program}`,
        ],
        { cwd: import.meta.dirname, encoding: 'utf-8' },
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe('NxRuntime', () => {
    it('ends every task of a process at one signal, which they await through one listener that goes with the last', () => {
        const { stdout, stderr } = run(`const listening = () => ['SIGINT', 'SIGTERM', 'SIGHUP'].map((name) => process.listenerCount(name));
const idle = listening();
const started = Array.from({ length: ${TASKS} }, () => Promise.withResolvers());
const tasks = started.map(({ resolve }) => NxRuntime(Effect.andThen(Effect.sync(() => resolve(true)), Effect.sleep('1 hour'))));
await Promise.all(started.map(({ promise }) => promise));
const running = listening();
process.kill(process.pid, 'SIGTERM');
const ended = await Promise.allSettled(tasks);
console.log(JSON.stringify({ idle, running, after: listening(), reasons: ended.map(({ reason }) => reason?.message) }));
`);

        expect(stderr).toBe('');

        const { idle, running, after, reasons } = decodeAnswer(stdout);

        expect({ added: Array.zipWith(running, idle, (now, before) => now - before), after, reasons }).toStrictEqual({ added: [1, 1, 1], after: idle, reasons: Array.replicate('task cancelled by SIGTERM', TASKS) });
    });

    it('resolves the tool path and trace when the task runs', () => {
        const { stdout, stderr } = run(`const command = [process.execPath, '--eval', "console.log(JSON.stringify({ current: process.env.PATH.endsWith('current'), trace: process.env.TRACEPARENT, baggage: process.env.BAGGAGE }))"];
Object.assign(process.env, { PATH: 'previous', TRACEPARENT: 'ambient', BAGGAGE: 'source=parent' });
const task = ExecutorCommand.run({ command }, { root: process.cwd(), __unparsed__: [] });
process.env.PATH = 'current';
await NxRuntime(task);`);

        expect({ stdout, stderr }).toStrictEqual({ stdout: `${Formatter.formatJson({ current: true })}\n`, stderr: '' });
    });

    it('lets the tool of a cancelled task finish what it does on the signal', () => {
        const { stdout, stderr } = run(`const command = ['sh', '-c', 'trap "sleep 0.5; echo finished; exit" TERM; kill -TERM "$PPID"; sleep 60 & wait'];
await NxRuntime(ExecutorCommand.run({ command }, { root: process.cwd(), __unparsed__: [] })).catch(({ message }) => console.log(message));
`);

        expect({ stdout, stderr }).toStrictEqual({ stdout: 'finished\ntask cancelled by SIGTERM\n', stderr: '' });
    });

    it('names each stalled task and its wait only when verbose logging was enabled at startup', () => {
        const { stdout, stderr } = run(`import { mock } from 'node:test';
mock.timers.enable({ apis: ['Date', 'setInterval'] });
mock.method(process.hrtime, 'bigint', () => BigInt(Date.now()) * 1_000_000n);
const start = async (prefix) => {
    const tasks = Object.entries({
        single: Effect.never,
        sequential: Effect.promise(() => Promise.withResolvers().promise),
        first: Effect.flatMap(Deferred.make(), Deferred.await),
        second: Effect.flatMap(TxDeferred.make(), TxDeferred.await),
    }).map(([name, effect]) => {
        const { promise, resolve } = Promise.withResolvers();
        const wait = Effect.fn(prefix + name)(function* () {
            resolve(yield* Effect.fiberId);
            return yield* effect;
        });
        return { promise, wait };
    });
    const [single, sequential, ...batched] = tasks;
    const ended = [
        NxRuntime(single.wait()),
        Array.fromAsync(NxRuntime.batch(Stream.fromEffect(sequential.wait()))),
        Array.fromAsync(NxRuntime.batch(Stream.mapEffect(Stream.fromIterable(batched), ({ wait }) => wait(), { concurrency: 'unbounded' }))),
    ];
    return { ended, ids: await Promise.all(tasks.map(({ promise }) => promise)) };
};
delete process.env.NX_VERBOSE_LOGGING;
const unwatched = await start('unwatched-');
process.env.NX_VERBOSE_LOGGING = 'true';
const watched = await start('');
mock.timers.tick(5000);
mock.timers.tick(5000);
process.emit('SIGTERM', 'SIGTERM');
await Promise.allSettled([...unwatched.ended, ...watched.ended]);
process.stdout.write(watched.ids.join(' '));
`);

        const [single, sequential, first, second] = stdout.split(' ');
        assert.includeMembers(stderr.split('\n'), [`#${single} single: waits for Effect.never`, `#${sequential} sequential: waits outside the program`, `#${first} first: waits for Deferred`, `#${second} second: waits for TxRef`]);

        expect(stderr).not.toContain('unwatched');
    });
});

describe('NxRuntime.lock', () => {
    it.for([
        { waited: '4999 millis', warnings: 0 },
        { waited: '5 seconds', warnings: 1 },
        { waited: '1 hour', warnings: 1 },
    ] as const)('takes a lock another task releases after $waited, having named it in $warnings warnings', async ({ waited, warnings }) => {
        const warned = vi.spyOn(console, 'warn').mockReturnValue(undefined);
        using folder = mkdtempDisposableSync(join(tmpdir(), 'hold-'));
        const path = join(folder.path, 'tree.lock');
        const other = new FileLock(path);
        other.lock();

        const acquisition = Effect.gen(function* () {
            const waiting = yield* NxRuntime.lock(path).pipe(Effect.andThen(Effect.sync(() => new FileLock(path).check())), Effect.scoped, Effect.forkChild);
            yield* TestClock.testClockWith((clock) => Effect.sync(() => clock.stateUnsafe().sleeps.length)).pipe(Effect.repeat({ until: (sleeping) => sleeping > 0 }));
            yield* TestClock.adjust(waited);
            other.unlock();
            return yield* Fiber.join(waiting);
        }).pipe(Effect.provide(TestClock.layer()));

        await expect(NxRuntime(acquisition)).resolves.toBe(true);
        expect({ warned: warned.mock.calls, held: new FileLock(path).check() }).toStrictEqual({ warned: Array.take([[`waits for ${path}, which another task holds`]], warnings), held: false });
    });
});
