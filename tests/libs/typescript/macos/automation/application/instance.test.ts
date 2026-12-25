import { assert, describe, it } from '@effect/vitest';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Result, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstance = Schema.decodeSync(Instance.fields.instance);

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
