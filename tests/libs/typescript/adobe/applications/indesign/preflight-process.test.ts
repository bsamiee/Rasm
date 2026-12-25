import { assert } from '@effect/vitest';
import { PreflightProcess } from '@rasm/indesign/preflight-process';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('PreflightProcess', (it) => {
    it.effect(
        'nests each error under the nearest issue above it one level shallower, and removes the process it added',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const profile = FakeInDesign.domObject('PreflightProfile', '/preflightProfile[0]', { name: 'Press' });
            const document = FakeInDesign.domObject('Document', '/document[@id=7]', { createTOC: () => undefined, preflightOptions: { preflightOff: false, preflightWorkingProfile: profile }, preflightProfiles: FakeInDesign.collection([]) });
            const remove = vi.fn<() => void>();
            const add = vi.fn<(target: unknown, profile: unknown) => unknown>(() => ({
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
            assert.deepStrictEqual(yield* PreflightProcess.run({ profile: 'Press' }), [
                {
                    targetObject: { type: 'Document', specifier: '/document[@id=7]', valid: true, name: Option.none() },
                    appliedProfile: { type: 'PreflightProfile', specifier: '/preflightProfile[0]', valid: true, name: Option.some('Press') },
                    aggregatedResults: [
                        {
                            label: 'Text',
                            details: {},
                            issues: [
                                { label: 'Overset', page: '4', info: 'Story', details: { Characters: '12' }, issues: [{ label: 'Frame', page: '4', details: { Name: 'Lead' }, issues: [] }] },
                                { label: 'Missing font', page: '9', details: {}, issues: [] },
                            ],
                        },
                        { label: 'Images', details: {}, issues: [{ label: 'Low resolution', page: '11', info: 'Image', details: { DPI: '72' }, issues: [] }] },
                    ],
                },
            ]);
            assert.deepStrictEqual(add.mock.calls, [[document, profile]]);
            assert.strictEqual(remove.mock.calls.length, 1);
        }),
    );
});
