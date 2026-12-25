import { expect, mock } from 'claude-code/testing';
import { evaluate } from '#/sample-plugin/tests/evaluate';
import { it } from '#/sample-plugin/tests/it';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [FIXTURES] ------------------------------------------------------------------------

const FAR = 9_000_000_000_000;
const NONE = { value: { _id: 'Option', _tag: 'None' } };
const VERSION = { value: { version: '1.0.0' } };
const some = (value: unknown) => ({ value: { _id: 'Option', _tag: 'Some', value } });

// --- [TESTS] ---------------------------------------------------------------------------

it('recomputes a conflicting update against the winning write', async ($, on) => {
    const versions = new Recorder<number | undefined>();
    on('store.set', { key: 'total' }, async (_, e, next) => {
        versions.add(e.ifVersion);
        await (versions.entries.length === 1 ? next({ key: 'total', value: 19 }) : undefined);
        return next(e);
    });
    mock.store(on, { total: 7 });

    expect(await evaluate($, 'Total.add', 5, 3)).toStrictEqual(some(24));
    expect(versions.entries).toStrictEqual([1, 2]);
});

it('fails an update that loses every try its schedule allows, leaving the winner', async ($, on) => {
    const written = new Recorder<unknown>();
    on('store.set', { key: 'total' }, async (_, e, next) => {
        written.add(e.value);
        await next({ key: 'total', value: 99 });
        return next(e);
    });
    mock.store(on, { total: 7 });

    expect(await evaluate($, 'Total.add', 1, 2)).toStrictEqual({ failure: { _tag: 'Conflict', owner: 'total' } });
    expect(written.entries).toStrictEqual([8, 100, 100]);
});

it('writes nothing where the change keeps the value or the value breaks the schema', async ($, on) => {
    const written = new Recorder<unknown>();
    on('store.set', { key: 'total' }, (_, e, next) => {
        written.add(e.value);
        return next(e);
    });
    mock.store(on, { total: 'seven' });

    expect(await evaluate($, 'Total.add', 1, 3)).toMatchObject({ failure: { _tag: 'InvalidReply' } });

    await evaluate($, 'Total.set', 7);

    expect(await evaluate($, 'Total.keep')).toStrictEqual(NONE);
    expect(written.entries).toStrictEqual([7]);
});

const LEASES = [
    { held: 'by a live owner', lease: { owner: 'first', expiresAtMs: FAR }, isAlive: true, isTaken: false },
    { held: 'by an owner that is gone', lease: { owner: 'first', expiresAtMs: FAR }, isAlive: false, isTaken: true },
    { held: 'past its time by a live owner', lease: { owner: 'first', expiresAtMs: 1 }, isAlive: true, isTaken: true },
    { held: 'as a value that is no lease', lease: { damaged: true }, isAlive: true, isTaken: true },
];

it('takes a lock from an owner gone or past its time, holds it, and clears it on release', async ($, on) => {
    const during = new Recorder<unknown>();
    on('session.version', async () => {
        during.add(await evaluate($, 'Lease.read'));
        return VERSION;
    });
    mock.store(on);
    const outcomes = await Array.fromAsync(LEASES, async ({ held, lease, isAlive }) => {
        await evaluate($, 'Lease.write', lease);
        return { held, taken: await evaluate($, 'Lease.take', 'second', isAlive), after: await evaluate($, 'Lease.read') };
    });

    expect(outcomes).toStrictEqual(LEASES.map(({ held, lease, isTaken }) => ({ held, taken: { value: isTaken }, after: isTaken ? NONE : some(lease) })));
    expect(during.entries).toStrictEqual(LEASES.map(({ lease, isTaken }) => some(isTaken ? { owner: 'second', expiresAtMs: expect.any(Number) } : lease)));
});

it('renews a lock held longer than its time, also after a renewal the store refused, and clears it on release', async ($, on) => {
    const written = new Recorder<number | undefined>();
    const tries = Array.from({ length: 3 }, () => Promise.withResolvers<void>());
    on('store.set', { key: 'lease' }, async (_, e, next) => {
        written.add(e.ifVersion);
        const answer = await (written.entries.length === 2 ? { deny: 'busy' } : next(e));
        tries[written.entries.length - 1]?.resolve();
        return answer;
    });
    on('session.version', () => Promise.all(tries.map(({ promise }) => promise)).then(() => VERSION));
    mock.store(on);

    expect(await evaluate($, 'Lease.take', 'first', true)).toStrictEqual({ value: true });
    expect(written.entries).toStrictEqual([0, 1, 1]);
    expect(await evaluate($, 'Lease.read')).toStrictEqual(NONE);
});

it('refuses an expired lock another owner takes first', async ($, on) => {
    const winner = { owner: 'winner', expiresAtMs: FAR };
    on('session.version', () => VERSION);
    on('store.set', { key: 'lease' }, async (_, e, next) => {
        await (e.ifVersion === undefined ? undefined : next({ key: 'lease', value: winner }));
        return next(e);
    });
    mock.store(on, { lease: { owner: 'expired', expiresAtMs: 1 } });

    expect(await evaluate($, 'Lease.take', 'loser', true)).toStrictEqual({ value: false });
    expect(await evaluate($, 'Lease.read')).toStrictEqual(some(winner));
});

it('leaves a lock a later owner took over as its first owner releases it', async ($, on) => {
    const later = { owner: 'later', expiresAtMs: FAR };
    on('session.version', async () => {
        await evaluate($, 'Lease.write', later);
        return VERSION;
    });
    mock.store(on);

    expect(await evaluate($, 'Lease.take', 'first', true)).toStrictEqual({ value: true });
    expect(await evaluate($, 'Lease.read')).toStrictEqual(some(later));
});

it('finds a detached program an earlier version of the mod stored', async ($, on) => {
    on('session.id', () => ({ value: 's1' }));
    mock.store(on, { 'detached/s1/worker': { key: 'worker', name: 'build', session: 's1', owner: { pid: 1, start: 0 }, copy: 'earlier', pid: 2, supervisor: 3, start: 0, folder: '/runs/worker' } });

    expect(await evaluate($, 'DetachedProcesses.find', 'worker')).toMatchObject({ value: { _tag: 'Some', value: { key: 'worker', loadId: 'earlier', pid: 2 } } });
});
