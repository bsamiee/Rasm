import { describe, expect, it } from '@effect/vitest';
import { makePlatform } from '@rasm/claude-harness/host/platform';
import { makeStore } from '@rasm/claude-harness/host/store';
import { Detached } from '@rasm/claude-harness/session/detached';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Store } from '@rasm/claude-harness/session/store';
import { Array, DateTime, Effect, Match, MutableRef, Option } from 'effect';
import { ChildProcess } from 'effect/process';
import { FakeEngine } from '#/fake-engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NEW_YEAR = DateTime.makeUnsafe('2026-01-01T00:00:00Z');
const BUILD = { key: 'worker', name: 'build', command: ChildProcess.make('echo', ['hi']) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const sessionOf = ({
    id = 'session-a',
    backing = FakeEngine.store(),
    owners = '12 Thu Jan 01 00:00:00 2026\n',
    launched = '501 502\n',
    ended = { stdout: '0\n' },
}: { readonly id?: string; readonly backing?: ReturnType<typeof FakeEngine.store>; readonly owners?: string; readonly launched?: string; readonly ended?: { readonly stdout: string; readonly code?: number } } = {}) => {
    const ran = MutableRef.make<readonly (readonly string[])[]>([]);
    const { noun } = FakeEngine.children((argv) =>
        Match.value(argv).pipe(
            Match.when(
                (words) => words.includes('ps'),
                () => ({ stdout: owners, code: owners === '' ? 1 : 0 }),
            ),
            Match.when(
                (words) => words.some((word) => word.includes('mkfifo')),
                () => ({ stdout: launched }),
            ),
            Match.orElse(() => ended),
        ),
    );
    const host = FakeEngine.make({
        session: { id: () => Promise.resolve(id) },
        fs: { stat: () => Promise.resolve({ kind: 'file', isLink: false, size: 2, mtimeMs: 1_700_000_000_000 }) },
        store: backing.noun,
        process: {
            ...noun,
            hookEnv: () => Promise.resolve({ CLAUDE_PLUGIN_DATA: '/sample/data', CLAUDE_PID: '12' }),
            run: (argv) => {
                MutableRef.update(ran, Array.append(argv));
                return Promise.resolve({ stdout: '', stderr: '', exitCode: 0, signal: null, isStdoutTruncated: false, isStderrTruncated: false });
            },
        },
    });
    return {
        ran,
        use: Effect.fnUntraced(
            function* <A, E, R>(task: (detached: Detached['Service']) => Effect.Effect<A, E, R>) {
                const { service } = yield* FakeEngine.engine(host);
                return yield* Detached.make.pipe(Effect.provideService(Engine, service), Effect.provideService(Store, makeStore(host)), Effect.flatMap(task));
            },
            Effect.provide(makePlatform(host)),
        ),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Detached, () => {
    it.effect('starts a command owned by the running Claude process, found again by its key', () =>
        Effect.gen(function* () {
            const { use } = sessionOf();
            const started = yield* use(({ start }) => start(BUILD));

            expect(started).toMatchObject({ key: 'worker', name: 'build', session: 'session-a', pid: 501, supervisor: 502, owner: { pid: 12, start: NEW_YEAR } });
            expect(started.folder).toMatch(/^\/sample\/data\/detached\/[\d\-a-f]{36}$/v);
            expect(yield* use(({ find }) => find('worker'))).toStrictEqual(Option.some(started));
        }),
    );

    it.effect('lists the children of its own session alone', () =>
        Effect.gen(function* () {
            const backing = FakeEngine.store();
            const own = sessionOf({ backing });
            const other = sessionOf({ backing, id: 'session-b' });
            const started = yield* own.use(({ start }) => start(BUILD));

            expect(yield* own.use(({ children }) => children)).toStrictEqual([started]);
            expect(yield* other.use(({ children }) => children)).toStrictEqual([]);
        }),
    );

    it.effect('claims a child for the copy of the mod that asks, and stores the claim', () =>
        Effect.gen(function* () {
            const { use } = sessionOf();
            const started = yield* use(({ start }) => start(BUILD));
            const { copy, claimed, held } = yield* use(({ copy: asking, claim, find }) => Effect.all({ copy: Effect.succeed(asking), claimed: claim(started), held: find('worker') }));

            expect(copy).not.toBe(started.copy);
            expect({ ...claimed }).toStrictEqual({ ...started, copy });
            expect(held).toStrictEqual(Option.some(claimed));
        }),
    );

    it.effect.each([
        { fault: 'CLAUDE_PID names no running process', given: { owners: '' }, reason: { _tag: 'Unconfigured', missing: ['CLAUDE_PID'] } },
        { fault: 'the launch prints no process ids', given: { launched: 'bad-output\n' }, reason: { _tag: 'InvalidReply', detail: 'bad-output\n' } },
    ])('refuses to start where $fault', ({ given, reason }) =>
        Effect.gen(function* () {
            const refused = yield* sessionOf(given).use(({ start }) => Effect.flip(start(BUILD)));

            expect(refused).toMatchObject({ reason });
        }),
    );

    it.effect('ends the process group of a child it could not store', () =>
        Effect.gen(function* () {
            const { use, ran } = sessionOf({ backing: FakeEngine.store({}, { failSet: true }) });
            const refused = yield* use(({ start }) => Effect.flip(start(BUILD)));

            expect(refused).toMatchObject({ reason: { _tag: 'Failed', event: 'store.set' } });
            expect(MutableRef.get(ran)).toStrictEqual([['kill', '-s', 'TERM', '--', '-501']]);
        }),
    );

    it.effect('ends and forgets the children whose owner is gone or whose pid another process took, in any session', () =>
        Effect.gen(function* () {
            const backing = FakeEngine.store();
            const started = DateTime.toEpochMillis(NEW_YEAR);
            [
                { key: 'live', session: 's1', pid: 601, owner: 100 },
                { key: 'reused', session: 's1', pid: 701, owner: 200 },
                { key: 'gone', session: 's2', pid: 801, owner: 300 },
            ].forEach(({ key, session, pid, owner }) => {
                backing.put(`detached/${session}/${key}`, { key, name: key, session, owner: { pid: owner, start: started }, copy: 'copy', pid, supervisor: pid + 1, start: started, folder: `/sample/detached/${key}` });
            });
            const { use, ran } = sessionOf({ backing, owners: '100 Thu Jan 01 00:00:00 2026\n200 Fri Jan 02 00:00:00 2026\n' });
            yield* use(({ reconcile }) => reconcile);

            expect(new Set(MutableRef.get(ran).map((argv) => [argv[0], argv.at(-1)].join(' ')))).toStrictEqual(new Set(['kill -701', 'bash /sample/detached/reused', 'kill -801', 'bash /sample/detached/gone']));
            expect(yield* Effect.promise(() => backing.noun.keys())).toStrictEqual(['detached/s1/live']);
        }),
    );

    it.effect.each([
        { ended: { stdout: '7\n' }, ending: Detached.Ending.Exited({ code: 7, end: DateTime.makeUnsafe(1_700_000_000_000) }) },
        { ended: { stdout: '' }, ending: Detached.Ending.Lost() },
        { ended: { stdout: '1e2\n' }, ending: Detached.Ending.Lost() },
        { ended: { stdout: '', code: 1 }, ending: Detached.Ending.Lost() },
    ])('waits for a child, whose status read as $ended tells $ending._tag', ({ ended, ending }) =>
        Effect.gen(function* () {
            const { use } = sessionOf({ ended });
            const child = yield* use(({ start }) => start(BUILD));

            expect(yield* use(({ wait }) => wait(child))).toStrictEqual(ending);
        }),
    );
});
