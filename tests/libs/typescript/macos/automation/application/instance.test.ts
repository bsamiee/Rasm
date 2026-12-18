import { assert, describe, it } from '@effect/vitest';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Result, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const instance = (pid: string, url: string, options: Partial<Pick<Instance, 'state' | 'identifier'>> = {}) =>
    Instance.make({ instance: Schema.decodeSync(Instance.fields.instance)(pid), identifier: options.identifier ?? 'example.canvas', url: new URL(url), state: options.state ?? { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] }, listeningPorts: Result.succeed([]) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Instance.forApplication', () => {
    const target = { url: new URL('file:///Applications/Canvas.app'), identifier: 'example.canvas' };
    const own = instance('10@100', 'file:///Applications/Canvas.app');
    const ownFailed = instance('11@110', 'file:///Applications/Canvas.app', { state: { _tag: 'failed', failure: AutomationError.of({ _tag: 'Absent' }, 'canvas') } });
    const held = instance('20@200', 'file:///Applications/Copy.app');
    const foreign = instance('30@300', 'file:///Applications/Other.app');
    const exited = instance('40@400', 'file:///Applications/Canvas.app', { state: { _tag: 'exited', termination: { _tag: 'status', status: 0 } } });
    const unrelated = instance('50@500', 'file:///Applications/Other.app', { identifier: 'example.palette' });

    it.each([
        { name: 'matches a running instance of its own bundle', rows: [own, held, foreign, exited, unrelated], matched: ['10@100'], foreign: ['30@300'] },
        { name: 'matches an attached copy when its own bundle does not run', rows: [held, foreign, exited, unrelated], matched: ['20@200'], foreign: ['30@300'] },
        { name: 'matches an instance whose state could not be read', rows: [ownFailed, foreign], matched: ['11@110'], foreign: ['30@300'] },
        { name: 'matches neither an exited instance nor another application', rows: [exited, unrelated], matched: [], foreign: [] },
        { name: 'matches nothing in an empty snapshot', rows: [], matched: [], foreign: [] },
    ])('$name', ({ rows, matched, foreign: other }) => {
        const result = Instance.forApplication(rows, ({ instance: id }) => id === held.instance)(target);
        assert.deepStrictEqual({ matched: result.matched.map(Struct.get('instance')), foreign: result.foreign.map(Struct.get('instance')) }, { matched, foreign: other });
    });
});
