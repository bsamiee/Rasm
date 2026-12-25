import { basename } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Workload } from '@rasm/bench/workload';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceSnapshot } from '@rasm/macos-automation/interface/snapshot';
import { Array, DateTime, Formatter, Option, Record, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const verify = ([changes, { application, containers }]: ReturnType<InterfaceMap['observe']>, { build, controls }: ReturnType<typeof scan>, readCount: number) => {
    const entry = Option.getOrThrow(Record.get(containers, CONTAINER));
    assert.deepStrictEqual(
        changes.map((change) => (change._tag === 'Relabeled' ? [change.locator, Option.getOrThrow(change.from), Option.getOrThrow(change.to)] : [change._tag, change.locator])),
        readCount === 1 ? [CONTAINER, ...controls.map(Struct.get('locator'))].map((locator) => ['Appeared', locator]) : controls.flatMap(({ locator, before, label }) => (before === label ? [] : [[locator, `${before} of <private>`, `${label} of <private>`]])),
    );
    assert.deepStrictEqual(
        Record.map(entry.controls, ({ label, retired, stats }) => ({ label: Option.getOrThrow(label).text, retired: Option.isSome(retired), seen: stats.seen, first: DateTime.formatIso(stats.first), firstBuild: Option.getOrThrow(stats.firstBuild), lastBuild: Option.getOrThrow(stats.lastBuild) })),
        Record.fromIterableWith(controls, ({ locator, label }) => [locator, { label: `${label} of <private>`, retired: false, seen: readCount, first: FIRST.at, firstBuild: FIRST.build, lastBuild: build }]),
    );
    assert.deepStrictEqual([application.builds[0], Option.getOrThrow(entry.container.title)], [build, '<private> @ 100%']);
};

// --- [FIXTURES] ------------------------------------------------------------------------

const USER = { username: 'architect', fullName: 'Alice Doe', homedir: '/Users/architect' };
const DOCUMENT = `${USER.homedir}/Briefs/brief.indd`;
const CONTAINER = Formatter.formatJson([{ key: { document: { type: 'com.adobe.indesign-document' } }, role: 'AXWindow' }]);
const FIRST = { build: '22.1.0.19', at: '2026-12-01T10:00:00.000Z', relabeled: '', suffix: '', shift: [0, 0] } as const;
const LATER = { ...FIRST, at: '2026-12-01T10:05:00.000Z', relabeled: ' (updated)' } as const;
const UPDATED = { ...LATER, build: '22.2.0.1', suffix: ' (revised)', shift: [3, 2] } as const;

const scan = (count: number, { build, at, relabeled, suffix, shift: [dx, dy] }: typeof FIRST | typeof LATER | typeof UPDATED) => {
    const controls = Array.makeBy(count, (index) => {
        const panel = `Panel ${Math.floor(index / 50)}`;
        const positional = index % 5 === 0;
        return {
            locator: Formatter.formatJson(positional ? ['AXButton', `Panel action ${index}${suffix}`] : [{ key: { identifier: { value: `control-${index}` } }, role: 'AXTextField' }]),
            descriptor: positional ? { kind: 'action' as const, role: 'AXButton', help: 'Apply property', positional, parent: Formatter.formatJson(['AXGroup', panel]) } : { kind: 'text' as const, role: 'AXTextField', help: 'Edit property', positional, section: panel },
            before: `Property ${index}`,
            label: `Property ${index}${index % 17 === 0 ? relabeled : ''}`,
            frame: [
                [16 + (index % 12) * 100 + dx, 48 + Math.floor(index / 12) * 28 + dy],
                [90, 22],
            ] as const,
            value: positional ? false : `${index} pt`,
        };
    });
    return {
        build,
        controls,
        observation: Schema.decodeSync(InterfaceSnapshot)({
            build,
            container: CONTAINER,
            kind: 'window',
            title: `${basename(DOCUMENT)} @ 100%`,
            modal: false,
            layer: 0,
            size: [1220, 48 + Math.ceil(count / 12) * 28],
            opened: at,
            at,
            truncated: false,
            documents: [DOCUMENT, pathToFileURL(DOCUMENT).href],
            conditions: [{ _tag: 'documents', held: true }, { _tag: 'modal' }],
            controls: Record.fromIterableWith(controls, ({ locator, descriptor, label }) => [locator, { ...descriptor, label: { text: `${label} of ${basename(DOCUMENT)}` } }]),
            layout: Record.fromIterableWith(controls, ({ locator, frame }) => [locator, frame]),
            values: Record.fromIterableWith(controls, ({ locator, value }) => [locator, value]),
        }),
    };
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/macos-automation/interface/map', () => {
    it('merges a window scan into the interface map', ({ bench }) =>
        Workload.measure(
            bench,
            [100, 1000].map((count) => {
                const first = scan(count, FIRST);
                return [count, { first, later: scan(count, LATER), updated: scan(count, UPDATED), initialMap: InterfaceMap.empty.observe(first.observation, USER)[1] }] as const;
            }),
            (workload) => [
                workload('interfaceMap.observe first scan controls', { work: ({ first }) => InterfaceMap.empty.observe(first.observation, USER), verify: (output, { first }) => verify(output, first, 1) }),
                workload('interfaceMap.observe later scan controls', { work: ({ initialMap, later }) => initialMap.observe(later.observation, USER), verify: (output, { later }) => verify(output, later, 2) }),
                workload('interfaceMap.observe scan after application update controls', { work: ({ initialMap, updated }) => initialMap.observe(updated.observation, USER), verify: (output, { updated }) => verify(output, updated, 2) }),
            ],
        ));
});

describe('@rasm/macos-automation/interface/outline', () => {
    it('searches the live and the remembered interface', ({ bench }) =>
        Workload.measure(
            bench,
            [300, 3000].map((count) => {
                const elements = Array.makeBy(count, (index) => InterfaceElement.cases.control.make({ ref: index + 2, locator: `live-${index}`, kind: 'text', label: { text: `Field ${index}` }, section: `Panel ${Math.floor(index / 50)}` }));
                return [
                    count,
                    {
                        sought: Array.lastNonEmpty(elements),
                        captured: InterfaceOutline.make({
                            instance: Instance.fields.instance.make('4242@1'),
                            tree: { sequence: 0, elements: [InterfaceElement.cases.container.make({ ref: 1, locator: 'inspector', title: 'Object inspector', kind: 'panel', children: elements })] },
                            map: InterfaceMap.empty.observe(scan(count, FIRST).observation, USER)[1],
                        }),
                    },
                ] as const;
            }),
            (workload) => [
                workload('interfaceOutline.find elements', {
                    work: ({ sought, captured }) => new InterfaceOutline(captured).find({ query: `Object inspector > ${sought.section} > ${sought.label?.text}` }),
                    verify: (nodes, { sought }) =>
                        assert.deepStrictEqual(
                            nodes.map(({ live, element, path }) => [live, element, Option.getOrNull(path)]),
                            [[true, sought, `Object inspector > ${sought.section} > ${sought.label?.text}`]],
                        ),
                    digest: (nodes) => nodes.map(({ path }) => Option.getOrNull(path)),
                }),
            ],
        ));
});
