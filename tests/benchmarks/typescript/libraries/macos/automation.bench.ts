import { basename } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Workload } from '@rasm/bench/workload';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Array, DateTime, Formatter, identity, Option, Record, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const USER = { username: 'architect', homedir: '/Users/architect' };
const DOCUMENT = `${USER.homedir}/Briefs/brief.indd`;
const CONTAINER = Formatter.formatJson([{ key: { document: { type: 'com.adobe.indesign-document' } }, role: 'AXWindow' }]);
const FIRST = { build: '22.1.0.19', at: '2026-12-01T10:00:00.000Z', relabeled: '', suffix: '', shift: [0, 0] } as const;
const LATER = { ...FIRST, at: '2026-12-01T10:05:00.000Z', relabeled: ' (updated)' } as const;
const UPDATED = { ...LATER, build: '22.2.0.1', suffix: ' (revised)', shift: [3, 2] } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        observation: Schema.decodeSync(Element.Observation)({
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

const verify = ([changes, { application, containers }]: ReturnType<InterfaceMap['observe']>, { build, controls }: ReturnType<typeof scan>, seen: number) => {
    const entry = Option.getOrThrow(Record.get(containers, CONTAINER));
    assert.deepStrictEqual(
        changes.map((change) => (change._tag === 'Relabeled' ? [change.at, Option.getOrThrow(change.from), Option.getOrThrow(change.to)] : [change._tag, change.at])),
        seen === 1 ? [CONTAINER, ...controls.map(Struct.get('locator'))].map((locator) => ['Appeared', locator]) : controls.flatMap(({ locator, before, label }) => (before === label ? [] : [[locator, `${before} of <private>`, `${label} of <private>`]])),
    );
    assert.deepStrictEqual(
        Record.map(entry.controls, ({ label, retired, stats }) => ({ label: Option.getOrThrow(label).text, retired: Option.isSome(retired), seen: stats.seen, first: DateTime.formatIso(stats.first), since: Option.getOrThrow(stats.since), verified: Option.getOrThrow(stats.verified) })),
        Record.fromIterableWith(controls, ({ locator, label }) => [locator, { label: `${label} of <private>`, retired: false, seen, first: FIRST.at, since: FIRST.build, verified: build }]),
    );
    assert.deepStrictEqual([application.builds[0], Option.getOrThrow(entry.container.title)], [build, '<private> @ 100%']);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/macos-automation/interface/map.node', () => {
    it('merges a window scan into the interface map', ({ bench }) =>
        Workload.measure(
            bench,
            [100, 1000].map((count) => {
                const first = scan(count, FIRST);
                return [count, { first, later: scan(count, LATER), updated: scan(count, UPDATED), known: InterfaceMap.empty.observe(first.observation, USER)[1] }] as const;
            }),
            (workload) => [
                workload('interfaceMap.observe first scan controls', { work: ({ first }) => InterfaceMap.empty.observe(first.observation, USER), verify: (output, { first }) => verify(output, first, 1), cost: identity }),
                workload('interfaceMap.observe later scan controls', { work: ({ known, later }) => known.observe(later.observation, USER), verify: (output, { later }) => verify(output, later, 2), cost: identity }),
                workload('interfaceMap.observe scan after application update controls', { work: ({ known, updated }) => known.observe(updated.observation, USER), verify: (output, { updated }) => verify(output, updated, 2), cost: identity }),
            ],
        ));
});
