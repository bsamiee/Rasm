import { assert, layer } from '@effect/vitest';
import { preflight } from '@rasm/indesign/preflight';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign, inDesignTestLayer } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

layer(inDesignTestLayer, { buildPerTest: true })('preflight', (it) => {
    it.effect(
        'nests each error under the nearest row above it one level shallower, and removes the process it added',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const profile = FakeInDesign.domObject('PreflightProfile', '/preflightProfile[0]', { name: 'Press' });
            const document = FakeInDesign.domObject('Document', '/document[@id=7]', { createTOC: () => undefined, preflightOptions: { preflightOff: false, preflightWorkingProfile: profile }, preflightProfiles: FakeInDesign.collection([]) });
            const remove = vi.fn<() => void>();
            const add = vi.fn<(target: unknown, chosen: unknown) => unknown>(() => ({
                aggregatedResults: [
                    'Draft',
                    'Press',
                    [
                        [0, 'Text', '', '', []],
                        [1, 'Overset', '4', 'Story', [['Characters', '12']]],
                        [2, 'Frame', '4', '', [['Name', 'Lead']]],
                        [1, 'Missing font', '9', '', []],
                        [0, 'Images', '', '', []],
                        [3, 'Low resolution', '11', 'Image', [['DPI', '72']]],
                    ],
                ],
                waitForProcess: () => undefined,
                remove,
            }));
            Object.assign(app, { documents: FakeInDesign.collection([document]), preflightProfiles: FakeInDesign.collection([profile]), preflightProcesses: { add } });
            assert.deepStrictEqual(yield* preflight({ document: Option.none(), profile: Option.some('Press') }), [
                {
                    targetObject: { type: 'Document', specifier: '/document[@id=7]', valid: true, name: Option.none() },
                    appliedProfile: { type: 'PreflightProfile', specifier: '/preflightProfile[0]', valid: true, name: Option.some('Press') },
                    aggregatedResults: [
                        {
                            label: 'Text',
                            details: {},
                            rows: [
                                { label: 'Overset', page: '4', info: 'Story', details: { Characters: '12' }, rows: [{ label: 'Frame', page: '4', details: { Name: 'Lead' }, rows: [] }] },
                                { label: 'Missing font', page: '9', details: {}, rows: [] },
                            ],
                        },
                        { label: 'Images', details: {}, rows: [{ label: 'Low resolution', page: '11', info: 'Image', details: { DPI: '72' }, rows: [] }] },
                    ],
                },
            ]);
            assert.deepStrictEqual(add.mock.calls, [[document, profile]]);
            assert.strictEqual(remove.mock.calls.length, 1);
        }),
    );
});
