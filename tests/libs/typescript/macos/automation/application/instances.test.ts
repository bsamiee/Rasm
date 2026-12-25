import { assert, describe, it } from '@effect/vitest';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Instances } from '@rasm/macos-automation/application/instances';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Record, Result, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstance = Schema.decodeSync(Instance.fields.instance);

// --- [FIXTURES] ------------------------------------------------------------------------

const target = { url: new URL('file:///Applications/Canvas.app'), identifier: 'example.canvas' };
const instance = (identity: string, fields: Partial<Pick<Instance, 'state' | 'url' | 'identifier'>> = {}) => Instance.make({ ...target, state: { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] }, ...fields, instance: decodeInstance(identity), listeningPorts: Result.succeed([]) });
const own = instance('10@100');
const unread = instance('11@110', { state: { _tag: 'failed', failure: AutomationError.of({ _tag: 'absent' }, 'canvas') } });
const copy = instance('20@200', { url: new URL('file:///Applications/Copy.app') });
const exited = instance('40@400', { state: { _tag: 'exited', termination: { _tag: 'status', status: 0 } } });
const unrelated = instance('50@500', { url: copy.url, identifier: 'example.palette' });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Instances, () => {
    it.each([
        { name: 'splits the instances of an application by the bundle they run from', rows: [own, copy, exited, unrelated], here: ['10@100'], elsewhere: ['20@200'] },
        { name: 'counts an instance whose state could not be read as running', rows: [unread, copy], here: ['11@110'], elsewhere: ['20@200'] },
        { name: 'leaves out exited instances and other applications', rows: [exited, unrelated], here: [], elsewhere: [] },
    ])('$name', ({ rows, here, elsewhere }) => {
        assert.deepStrictEqual(
            Record.map(new Instances({ rows }).of(target), (found) => found.map(Struct.get('instance'))),
            { here, elsewhere },
        );
    });

    it('tells an exited instance and one never listed from a running one', () => {
        const instances = new Instances({ rows: [own, exited] });
        assert.deepStrictEqual(
            [own.instance, exited.instance, copy.instance].map((each) => instances.isRunning(each)),
            [true, false, false],
        );
    });
});
