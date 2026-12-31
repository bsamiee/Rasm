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

const copy = instance('20@200', { url: new URL('file:///Applications/Copy.app') });
const exited = instance('40@400', { state: { _tag: 'exited', termination: { _tag: 'status', status: 0 } } });
const own = instance('10@100');
const unread = instance('11@110', { state: { _tag: 'failed', failure: AutomationError.of({ _tag: 'absent' }, 'canvas') } });
const unrelated = instance('50@500', { url: copy.url, identifier: 'example.palette' });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Instances, () => {
    it.each([
        { name: 'splits the instances of an application by the bundle they run from', entries: [own, copy, exited, unrelated], sameBundle: ['10@100'], otherBundles: ['20@200'] },
        { name: 'counts an instance whose state could not be read as running', entries: [unread, copy], sameBundle: ['11@110'], otherBundles: ['20@200'] },
        { name: 'leaves out exited instances and other applications', entries: [exited, unrelated], sameBundle: [], otherBundles: [] },
    ])('$name', ({ entries, sameBundle, otherBundles }) => {
        assert.deepStrictEqual(
            Record.map(new Instances({ entries }).ofApplication(target), (matches) => matches.map(Struct.get('instance'))),
            { sameBundle, otherBundles },
        );
    });

    it('tells an exited instance and one never listed from a running one', () => {
        const instances = new Instances({ entries: [own, exited] });
        assert.deepStrictEqual(
            [own.instance, exited.instance, copy.instance].map((each) => instances.isRunning(each)),
            [true, false, false],
        );
    });
});
