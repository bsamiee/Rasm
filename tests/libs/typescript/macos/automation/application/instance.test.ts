import { assert, describe, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Result, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeState = Schema.decodeUnknownSync(Schema.toCodecJson(Instance.State));

// --- [TESTS] ---------------------------------------------------------------------------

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
