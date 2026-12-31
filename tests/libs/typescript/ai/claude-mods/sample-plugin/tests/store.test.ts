import { expect, mock } from 'claude-code/testing';
import { it } from '#/sample-plugin/tests/it';
import { operate } from '#/sample-plugin/tests/operate';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [FIXTURES] ------------------------------------------------------------------------

const FAR = 9_000_000_000_000;
const NONE = { value: { _id: 'Option', _tag: 'None' } };
const VERSION = { value: { version: '1.0.0' } };

const some = (value: unknown) => ({ value: { _id: 'Option', _tag: 'Some', value } });

const LEASES = [
    { holder: 'by a live owner', lease: { owner: 'first', expiresAtMs: FAR }, isAlive: true, isTaken: false },
    { holder: 'by an owner that is gone', lease: { owner: 'first', expiresAtMs: FAR }, isAlive: false, isTaken: true },
    { holder: 'past its time by a live owner', lease: { owner: 'first', expiresAtMs: 1 }, isAlive: true, isTaken: true },
    { holder: 'as a value that is no lease', lease: { damaged: true }, isAlive: true, isTaken: true },
];

// --- [TESTS] ---------------------------------------------------------------------------

it('recomputes a conflicting update against the winning write', async ($, on) => {
    const versions = new Recorder<number | undefined>();
    on('store.set', { key: 'total' }, async (_, e, next) => {
        versions.add(e.ifVersion);
        await (versions.entries.length === 1 ? next({ key: 'total', value: 19 }) : undefined);
        return next(e);
    });
    mock.store(on, { total: 7 });

    expect(await operate($, 'Total.add', 5, 3)).toStrictEqual(some(24));
    expect(versions.entries).toStrictEqual([1, 2]);
});

it('fails an update that loses every try its schedule allows, leaving the winner', async ($, on) => {
    const writes = new Recorder<unknown>();
    on('store.set', { key: 'total' }, async (_, e, next) => {
        writes.add(e.value);
        await next({ key: 'total', value: 99 });
        return next(e);
    });
    mock.store(on, { total: 7 });

    expect(await operate($, 'Total.add', 1, 2)).toStrictEqual({ failure: { _tag: 'Conflict', owner: 'total' } });
    expect(writes.entries).toStrictEqual([8, 100, 100]);
});

it('writes nothing where the change keeps the value or the value breaks the schema', async ($, on) => {
    const writes = new Recorder<unknown>();
    on('store.set', { key: 'total' }, (_, e, next) => {
        writes.add(e.value);
        return next(e);
    });
    mock.store(on, { total: 'seven' });

    expect(await operate($, 'Total.add', 1, 3)).toMatchObject({ failure: { _tag: 'InvalidReply' } });

    await operate($, 'Total.set', 7);

    expect(await operate($, 'Total.keep')).toStrictEqual(NONE);
    expect(writes.entries).toStrictEqual([7]);
});

it('takes a lock from an owner gone or past its time, holds it, and clears it on release', async ($, on) => {
    const during = new Recorder<unknown>();
    on('session.version', async () => {
        during.add(await operate($, 'Lease.read'));
        return VERSION;
    });
    mock.store(on);
    const outcomes = await Array.fromAsync(LEASES, async ({ holder, lease, isAlive }) => {
        await operate($, 'Lease.write', lease);
        return { holder, outcome: await operate($, 'Lease.take', 'second', isAlive), after: await operate($, 'Lease.read') };
    });

    expect(outcomes).toStrictEqual(LEASES.map(({ holder, lease, isTaken }) => ({ holder, outcome: { value: isTaken }, after: isTaken ? NONE : some(lease) })));
    expect(during.entries).toStrictEqual(LEASES.map(({ lease, isTaken }) => some(isTaken ? { owner: 'second', expiresAtMs: expect.any(Number) } : lease)));
});

it('renews a lock held longer than its time, also after a renewal the store refused, and clears it on release', async ($, on) => {
    const writes = new Recorder<number | undefined>();
    const tries = Array.from({ length: 3 }, () => Promise.withResolvers<void>());
    on('store.set', { key: 'lease' }, async (_, e, next) => {
        writes.add(e.ifVersion);
        const answer = await (writes.entries.length === 2 ? { deny: 'busy' } : next(e));
        tries[writes.entries.length - 1]?.resolve();
        return answer;
    });
    on('session.version', () => Promise.all(tries.map(({ promise }) => promise)).then(() => VERSION));
    mock.store(on);

    expect(await operate($, 'Lease.take', 'first', true)).toStrictEqual({ value: true });
    expect(writes.entries).toStrictEqual([0, 1, 1]);
    expect(await operate($, 'Lease.read')).toStrictEqual(NONE);
});

it('refuses an expired lock another owner takes first', async ($, on) => {
    const winner = { owner: 'winner', expiresAtMs: FAR };
    on('session.version', () => VERSION);
    on('store.set', { key: 'lease' }, async (_, e, next) => {
        await (e.ifVersion === undefined ? undefined : next({ key: 'lease', value: winner }));
        return next(e);
    });
    mock.store(on, { lease: { owner: 'expired', expiresAtMs: 1 } });

    expect(await operate($, 'Lease.take', 'loser', true)).toStrictEqual({ value: false });
    expect(await operate($, 'Lease.read')).toStrictEqual(some(winner));
});

it('leaves a lock a later owner took over as its first owner releases it', async ($, on) => {
    const later = { owner: 'later', expiresAtMs: FAR };
    on('session.version', async () => {
        await operate($, 'Lease.write', later);
        return VERSION;
    });
    mock.store(on);

    expect(await operate($, 'Lease.take', 'first', true)).toStrictEqual({ value: true });
    expect(await operate($, 'Lease.read')).toStrictEqual(some(later));
});
