import { spawnSync } from 'node:child_process';
import { mkdtempDisposableSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { FileLock } from '@nx/devkit/internal';
import { NxRuntime } from '@rasm/nx/runtime';
import { Array, Effect, Fiber, Formatter, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { describe, expect, it, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const TASKS = 12;
const run = (program: string) =>
    spawnSync(
        execPath,
        [
            '--input-type=module',
            '--eval',
            `import { Deferred, Effect, Stream } from ${Formatter.formatJson(import.meta.resolve('effect'))};
import { ExecutorCommand } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/executor-command'))};
import { NxRuntime } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/runtime'))};
${program}`,
        ],
        { cwd: import.meta.dirname, encoding: 'utf-8' },
    );
const decodeAnswer = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ idle: Schema.Array(Schema.Int), running: Schema.Array(Schema.Int), after: Schema.Array(Schema.Int), reasons: Schema.Array(Schema.String) })));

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

    it('lets the tool of a cancelled task finish what it does on the signal', () => {
        const { stdout, stderr } = run(`const command = ['sh', '-c', 'trap "sleep 0.5; echo finished; exit" TERM; kill -TERM "$PPID"; sleep 60 & wait'];
await NxRuntime(ExecutorCommand.run({ command }, { root: process.cwd(), __unparsed__: [] })).catch(({ message }) => console.log(message));
`);

        expect({ stdout, stderr }).toStrictEqual({ stdout: 'finished\ntask cancelled by SIGTERM\n', stderr: '' });
    });

    it('names what a silent task and each silent task of a batch wait for, where NX_VERBOSE_LOGGING was set as they started', () => {
        const { stdout, stderr } = run(`const { hrtime: { bigint }, pid } = process;
const { setInterval } = globalThis;
process.hrtime.bigint = () => bigint() * 100n;
globalThis.setInterval = (tick, delay) => setInterval(tick, delay / 100);
const alive = setInterval(() => {}, 100);
const start = async (...names) => {
    const [single, ...batched] = names.map((name) => {
        const { promise, resolve } = Promise.withResolvers();
        return { promise, wait: Effect.fn(name)(() => Effect.tap(Deferred.make(), () => Effect.sync(resolve)).pipe(Effect.flatMap(Deferred.await))) };
    });
    const ended = [NxRuntime(single.wait()), Array.fromAsync(NxRuntime.batch(Stream.mapEffect(Stream.fromIterable(batched), ({ wait }) => wait(), { concurrency: 'unbounded' })))];
    await Promise.all([single, ...batched].map(({ promise }) => promise));
    return ended;
};
delete process.env.NX_VERBOSE_LOGGING;
const unwatched = await start('unwatched', 'unwatchedFirst', 'unwatchedSecond');
process.env.NX_VERBOSE_LOGGING = 'true';
const watched = await start('single', 'first', 'second');
setTimeout(() => process.kill(pid, 'SIGTERM'), 1000);
await Promise.allSettled([...unwatched, ...watched]);
clearInterval(alive);
`);

        const waiting = stderr.split('\n').filter((line) => line.includes(': waits for Deferred'));

        expect(new Set(waiting.map((line) => line.replace(/^#\d+ /v, '')))).toStrictEqual(new Set(['single', 'first', 'second'].map((name) => `${name}: waits for Deferred`)));
        expect({ stdout, unwatched: stderr.includes('unwatched') }).toStrictEqual({ stdout: '', unwatched: false });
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
