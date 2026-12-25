import { Workload } from '@rasm/bench/workload';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { Array, Option, Record, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const OPENED = { locator: '["AXFloatingWindow","Object inspector"]', title: 'Object inspector' };
const CLOSED = { locator: '["AXDialog","Document properties"]', title: 'Document properties' };
const STATS = { seen: 1, missed: 0, first: '2026-12-01T10:00:00.000Z', last: '2026-12-01T10:00:00.000Z', lastOpened: '2026-12-01T10:00:00.000Z', persistent: true, unexplained: [] };

const control = (index: number) => ({ kind: 'text', label: { text: `Field ${index}` }, section: `Panel ${Math.floor(index / 50)}` }) as const;

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/automation-tools', () => {
    it('locator lookup over a captured interface', async ({ bench }) => {
        await Workload.measure(
            bench,
            [1000, 10_000].map(
                (count) =>
                    [
                        count,
                        {
                            count,
                            captured: InterfaceOutline.make({
                                instance: Instance.fields.instance.make('4242@1'),
                                tree: { sequence: 0, elements: [InterfaceElement.cases.container.make({ ref: 1, ...OPENED, kind: 'panel', children: Array.makeBy(count, (index) => InterfaceElement.cases.control.make({ ref: index + 2, locator: `live-${index}`, ...control(index) })) })] },
                                map: new InterfaceMap({
                                    application: InterfaceMap.empty.application,
                                    containers: {
                                        [CLOSED.locator]: Schema.decodeSync(InterfaceMap.Entry)({
                                            container: { title: CLOSED.title, kind: 'dialog', modal: true, readings: [], stats: STATS, openers: [] },
                                            controls: Record.fromEntries(Array.makeBy(count, (index) => [`remembered-${index}`, { role: 'AXTextField', positional: false, stats: STATS, ...control(index) }])),
                                        }),
                                    },
                                }),
                            }),
                        },
                    ] as const,
            ),
            (workload) => [
                workload('InterfaceOutline.locate elements', {
                    work: ({ count, captured }) => new InterfaceOutline(captured).locate(`live-${count - 1}`),
                    verify: (nodes, { count }) =>
                        assert.deepStrictEqual(
                            nodes.map(({ live, element, path }) => [live, 'ref' in element ? element.ref : undefined, Option.getOrNull(path)]),
                            [[true, count + 1, `${OPENED.title} > ${control(count - 1).section} > ${control(count - 1).label.text}`]],
                        ),
                    digest: (nodes) => nodes.map(({ path }) => Option.getOrNull(path)),
                }),
            ],
        );
    });
});
