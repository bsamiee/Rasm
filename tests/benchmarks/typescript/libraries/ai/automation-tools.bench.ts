import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { BenchmarkCase } from '@rasm/bench/case';
import { Oracle } from '@rasm/bench/oracle';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Array, DateTime, HashMap, Option, Record, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(100, 10_000);
const START = Temporal.Instant.from('2026-12-01T10:00:00Z').epochMilliseconds;
const FIELDS = ['Alignment', 'Stroke', 'Corner', 'Spacing', 'Tracking'];
const CONTAINERS = { live: { locator: '["AXFloatingWindow","Object inspector"]', title: 'Object inspector' }, remembered: { locator: '["AXDialog","Document properties"]', title: 'Document properties' } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (index: number) => `${Array.getUnsafe(FIELDS, index % FIELDS.length)} ${index}`;
const sectionOf = (index: number) => `Panel ${Math.floor(index / 50)}`;
const pathOf = (title: string, index: number) => `${title} > ${sectionOf(index)} > ${labelOf(index)}`;
const statsOf = (offset: number) => {
    const at = DateTime.formatIso(DateTime.makeUnsafe(START + offset * 1000));
    return { seen: 1, missed: 0, first: at, last: at, revision: at, persistent: true, unexplained: [] };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/automation-tools', () => {
    it('interface tree walk and locator lookup', async ({ bench }) => {
        const rows = Array.map(SIZES, (count) => {
            const target = count - 1;
            const fields: ConstructorParameters<typeof InterfaceIndex>[0] = {
                instance: Instance.fields.instance.make('4242@1'),
                tree: {
                    sequence: 1,
                    elements: [
                        Element.cases.container.make({
                            ref: 1,
                            locator: CONTAINERS.live.locator,
                            kind: 'panel',
                            title: CONTAINERS.live.title,
                            children: Array.makeBy(count, (index) => Element.cases.control.make({ ref: index + 2, locator: `live-${index}`, kind: 'text', label: { text: labelOf(index) }, section: sectionOf(index) })),
                        }),
                    ],
                },
                map: new InterfaceMap({
                    application: InterfaceMap.empty.application,
                    containers: {
                        [CONTAINERS.remembered.locator]: Schema.decodeUnknownSync(InterfaceMap.Entry)({
                            container: { title: CONTAINERS.remembered.title, kind: 'dialog', modal: true, scopes: [], stats: statsOf(0), openers: [] },
                            controls: Record.fromIterableWith(
                                Array.makeBy(count, (index) => index),
                                (index) => [`remembered-${index}`, { kind: 'text', role: 'AXTextField', positional: false, label: { text: labelOf(index) }, section: sectionOf(index), stats: statsOf(index) }],
                            ),
                        }),
                    },
                }),
                snapshots: HashMap.empty(),
                unvisited: HashMap.empty(),
                routes: HashMap.empty(),
                filled: HashMap.empty(),
            };
            return [
                BenchmarkCase.sync(bench, `InterfaceIndex.locate ${count} elements`, {
                    work: () => InterfaceIndex.locate(new InterfaceIndex(fields), `live-${target}`),
                    validate: (nodes) =>
                        assert.deepStrictEqual(
                            nodes.map(({ live, element, path }) => [live, 'ref' in element ? element.ref : undefined, Option.getOrNull(path)]),
                            [[true, target + 2, pathOf(CONTAINERS.live.title, target)]],
                        ),
                    fingerprint: (nodes) => nodes.map(({ path }) => Option.getOrNull(path)),
                }),
                BenchmarkCase.sync(bench, `InterfaceIndex.recall ${count} elements`, {
                    work: () => InterfaceIndex.recall(new InterfaceIndex(fields), CONTAINERS.remembered.locator),
                    validate: (nodes) =>
                        assert.deepStrictEqual(
                            nodes.map(({ live, token }) => [live, Option.getOrNull(token)]),
                            Array.makeBy(count, (index) => [false, pathOf(CONTAINERS.remembered.title, index)]),
                        ),
                    fingerprint: (nodes) => nodes.map(({ token }) => Option.getOrNull(token)),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
