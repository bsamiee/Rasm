import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertUndefined } from '@effect/vitest/utils';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Effect, Fiber, Result, Schema, Struct, SubscriptionRef } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstance = Schema.decodeSync(Instance.fields.instance);
const decodeState = Schema.decodeUnknownSync(Schema.toCodecJson(Instance.State));

// --- [FIXTURES] ------------------------------------------------------------------------

const target = { url: new URL('file:///Applications/Canvas.app'), identifier: 'example.canvas' };
const instance = (identity: string, fields: Partial<Pick<Instance, 'state' | 'url' | 'identifier'>> = {}) => Instance.make({ ...target, state: { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] }, ...fields, instance: decodeInstance(identity), listeningPorts: Result.succeed([]) });

// --- [TESTS] ---------------------------------------------------------------------------

describe('Instance.forApplication', () => {
    const own = instance('10@100');
    const ownFailed = instance('11@110', { state: { _tag: 'failed', failure: AutomationError.of({ _tag: 'absent' }, 'canvas') } });
    const held = instance('20@200', { url: new URL('file:///Applications/Copy.app') });
    const foreign = instance('20@300', { url: held.url });
    const exited = instance('40@400', { state: { _tag: 'exited', termination: { _tag: 'status', status: 0 } } });
    const unrelated = instance('50@500', { url: held.url, identifier: 'example.palette' });

    it.each([
        { name: 'matches a running instance of its own bundle', rows: [own, held, foreign, exited, unrelated], matched: ['10@100'], others: ['20@300'] },
        { name: 'matches an attached copy without conflating a reused PID', rows: [held, foreign, exited, unrelated], matched: ['20@200'], others: ['20@300'] },
        { name: 'matches an instance whose state could not be read', rows: [ownFailed, foreign], matched: ['11@110'], others: ['20@300'] },
        { name: 'matches neither an exited instance nor another application', rows: [exited, unrelated], matched: [], others: [] },
        { name: 'matches nothing in an empty snapshot', rows: [], matched: [], others: [] },
    ])('$name', ({ rows, matched, others }) => {
        const result = Instance.forApplication(rows, ({ instance: id }) => id === held.instance)(target);
        assert.deepStrictEqual({ matched: result.matched.map(Struct.get('instance')), foreign: result.foreign.map(Struct.get('instance')) }, { matched, foreign: others });
    });
});

describe('Instance.exit', () => {
    it.effect(
        'waits for an instance not listed yet, and ends once it exits',
        Effect.fnUntraced(function* () {
            const started = instance('10@100');
            const running = yield* SubscriptionRef.make<readonly Instance[]>([]);
            const exit = yield* Effect.forkChild(Instance.exit(running, started.instance), { startImmediately: true });
            yield* SubscriptionRef.set(running, [started]);
            yield* Effect.yieldNow;
            assertUndefined(exit.pollUnsafe());
            yield* SubscriptionRef.set(running, [instance('10@100', { state: { _tag: 'exited', termination: { _tag: 'status', status: 0 } } })]);
            yield* Fiber.join(exit);
        }),
    );
});

describe('Instance.State', () => {
    it('reads written bytes that fell between two samples', () => {
        const durations = ['user', 'system', 'runnable', 'pageWait', 'performanceUser', 'performanceSystem', 'secureSystem', 'performanceSecureSystem', 'billedSystem', 'servicedSystem', 'childUser', 'childSystem', 'childElapsed'];
        const counts = ['diskBytesRead', 'pageins', 'pageCacheHits', 'faults', 'copyOnWriteFaults', 'idleWakeups', 'interruptWakeups', 'contextSwitches', 'machSystemCalls', 'unixSystemCalls', 'messagesSent', 'messagesReceived', 'instructions', 'cycles', 'performanceInstructions', 'performanceCycles'];
        const energies = ['energy', 'performanceEnergy', 'billedEnergy', 'servicedEnergy', 'childPageins', 'childIdleWakeups', 'childInterruptWakeups'];
        const sizes = ['footprint', 'peakFootprint', 'intervalPeakFootprint', 'resident', 'wired', 'virtual', 'neuralFootprint', 'peakNeuralFootprint', 'intervalPeakNeuralFootprint', 'conclaveFootprint'];
        const spent = { ...Struct.Record([...durations, ...counts, ...energies], 0), cpuByQoS: {}, diskBytesWritten: -4096, logicalBytesWritten: -8192 };
        const end = { ...spent, ...Struct.Record([...sizes, 'uptime', 'threads', 'runningThreads', 'priority', 'descriptors'], 1), executableUUID: '1B4E28BA-2FA1-41D2-883F-0016D3CCA427', runsReslide: false };
        const state = decodeState({ _tag: 'running', active: true, status: { _tag: 'responding' }, windows: [], usage: { cause: 'writing', duration: 1000, ...spent, end } });
        const usage = Instance.State.matchOrElse(state, { running: (held) => held.usage }, () => undefined);
        assertDefined(usage);
        assert.deepStrictEqual(Struct.pick(Result.getOrThrow(usage), ['diskBytesWritten', 'logicalBytesWritten']), { diskBytesWritten: -4096, logicalBytesWritten: -8192 });
    });
});
