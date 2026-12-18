import { assert, it } from '@effect/vitest';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { collection, dom, hosted } = Host;
const { preflight } = await import('@rasm/indesign/preflight');

const profile = dom('PreflightProfile', '/preflightProfile[0]', { name: 'Press' });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('nests preflight errors by sibling boundaries and always removes the temporary process', () => {
    const target = dom('Document', '/document[@id=7]', { createTOC: () => undefined, preflightOptions: { preflightOff: false, preflightWorkingProfile: profile }, preflightProfiles: collection([]) });
    const remove = vi.fn<() => void>();
    const add = vi.fn<(...args: readonly unknown[]) => unknown>(() => ({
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
    return hosted(
        Effect.gen(function* () {
            const result = yield* preflight({ document: Option.none(), profile: Option.some('Press') });
            assert.deepStrictEqual(result, [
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
            assert.deepStrictEqual(add.mock.calls, [[target, profile]]);
            assert.strictEqual(remove.mock.calls.length, 1);
        }),
        { documents: collection([target]), preflightProfiles: collection([profile]), preflightProcesses: { add } },
    );
});
