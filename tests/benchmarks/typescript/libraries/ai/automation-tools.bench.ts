import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Workload } from '@rasm/bench/workload';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Array, HashMap, identity, Option, Record, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPENED = { locator: '["AXFloatingWindow","Object inspector"]', title: 'Object inspector' };
const CLOSED = { locator: '["AXDialog","Document properties"]', title: 'Document properties' };
const STATS = { seen: 1, missed: 0, first: '2026-12-01T10:00:00.000Z', last: '2026-12-01T10:00:00.000Z', revision: '2026-12-01T10:00:00.000Z', persistent: true, unexplained: [] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const control = (index: number) => ({ kind: 'text', label: { text: `Field ${index}` }, section: `Panel ${Math.floor(index / 50)}` }) as const;

const pathOf = (title: string, index: number) => `${title} > ${control(index).section} > ${control(index).label.text}`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/automation-tools', () => {
    it('locator lookup and recall over a captured interface', async ({ bench }) => {
        await Workload.measure(
            bench,
            [1000, 10_000].map(
                (count) =>
                    [
                        count,
                        {
                            count,
                            captured: {
                                instance: Instance.fields.instance.make('4242@1'),
                                tree: { sequence: 1, elements: [Element.cases.container.make({ ref: 1, ...OPENED, kind: 'panel', children: Array.makeBy(count, (index) => Element.cases.control.make({ ref: index + 2, locator: `live-${index}`, ...control(index) })) })] },
                                map: new InterfaceMap({
                                    application: InterfaceMap.empty.application,
                                    containers: {
                                        [CLOSED.locator]: Schema.decodeSync(InterfaceMap.Entry)({
                                            container: { title: CLOSED.title, kind: 'dialog', modal: true, scopes: [], stats: STATS, openers: [] },
                                            controls: Record.fromEntries(Array.makeBy(count, (index) => [`remembered-${index}`, { role: 'AXTextField', positional: false, stats: STATS, ...control(index) }])),
                                        }),
                                    },
                                }),
                                snapshots: HashMap.empty(),
                                unvisited: HashMap.empty(),
                                routes: HashMap.empty(),
                                filled: HashMap.empty(),
                            } satisfies ConstructorParameters<typeof InterfaceIndex>[0],
                        },
                    ] as const,
            ),
            (workload) => [
                workload('InterfaceIndex.locate elements', {
                    work: ({ count, captured }) => InterfaceIndex.locate(new InterfaceIndex(captured), `live-${count - 1}`),
                    verify: (nodes, { count }) =>
                        assert.deepStrictEqual(
                            nodes.map(({ live, element, path }) => [live, 'ref' in element ? element.ref : undefined, Option.getOrNull(path)]),
                            [[true, count + 1, pathOf(OPENED.title, count - 1)]],
                        ),
                    digest: (nodes) => nodes.map(({ path }) => Option.getOrNull(path)),
                    cost: identity,
                }),
                workload('InterfaceIndex.recall elements', {
                    work: ({ captured }) => InterfaceIndex.recall(new InterfaceIndex(captured), CLOSED.locator),
                    verify: (nodes, { count }) =>
                        assert.deepStrictEqual(
                            nodes.map(({ live, token }) => [live, Option.getOrNull(token)]),
                            Array.makeBy(count, (index) => [false, pathOf(CLOSED.title, index)]),
                        ),
                    digest: (nodes) => nodes.map(({ token }) => Option.getOrNull(token)),
                    cost: identity,
                }),
            ],
        );
    });
});
