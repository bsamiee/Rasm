import { basename, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { isDeepStrictEqual } from 'node:util';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, DateTime, Formatter, Option, pipe, Record, Schema, Struct } from 'effect';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const START = Temporal.Instant.from('2026-12-01T10:00:00Z').epochMilliseconds;
const USER = { username: 'architect', homedir: '/Users/architect' };
const DOCUMENT = join(USER.homedir, 'Briefs', 'brief.indd');
const DOCUMENT_NAME = basename(DOCUMENT);
const SCENARIOS = [
    { count: 120, kind: 'dialog', container: '["AXDialog","Document properties"]' },
    { count: 1000, kind: 'panel', container: '["AXFloatingWindow","Object inspector"]' },
    { count: 5000, kind: 'window', container: '[{"key":{"document":{"type":"com.adobe.indesign-document"}},"role":"AXWindow"}]' },
] satisfies Array.NonEmptyReadonlyArray<Pick<typeof Element.Observation.Encoded, 'kind' | 'container'> & { readonly count: number }>;
const INITIAL_BUILD = '22.1.0.19';
const REGIMES = {
    cold: { build: INITIAL_BUILD, minute: 0, offset: [0, 0], suffix: '' },
    incremental: { build: INITIAL_BUILD, minute: 5, offset: [0, 0], suffix: '' },
    shifted: { build: '22.2.0.1', minute: 5, offset: [3, 2], suffix: ' (revised)' },
} as const;
const FIELDS = ['Alignment', 'Stroke', 'Corner', 'Spacing', 'Tracking'];
const DECODE = Schema.decodeSync(Element.Observation);
const ENCODE = Schema.encodeSync(InterfaceMap.Entry);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPositional = (index: number) => index % 5 === 0;
const locatorOf = (index: number, regime: keyof typeof REGIMES) => (isPositional(index) ? Formatter.formatJson(['AXButton', `Panel action ${index}${REGIMES[regime].suffix}`]) : Formatter.formatJson([{ key: { identifier: { value: `control-${index}` } }, role: 'AXTextField' }]));
const instant = (minute: number) => DateTime.formatIso(DateTime.makeUnsafe(START + minute * 60_000));
const fieldOf = (index: number) => Array.getUnsafe(FIELDS, Math.floor(index / 5) % FIELDS.length);
const labelOf = (index: number, regime: keyof typeof REGIMES, document: string) => `${fieldOf(index)} ${index}${REGIMES[regime].minute !== 0 && index % 17 === 0 ? ' (updated)' : ''} of ${document}`;

const observation = ({ count, kind, container }: (typeof SCENARIOS)[number], regime: keyof typeof REGIMES) => {
    const {
        build,
        minute,
        offset: [dx, dy],
    } = REGIMES[regime];
    const rows = Array.makeBy(count, (index) => {
        const locator = locatorOf(index, regime);
        const positional = isPositional(index);
        const group = Math.floor(index / 50);
        const label = labelOf(index, regime, DOCUMENT_NAME);
        const control: (typeof Element.Observation.Encoded)['controls'][string] = positional
            ? { kind: 'action', role: 'AXButton', label: { text: label }, help: 'Apply palette property', positional: true, parent: Formatter.formatJson(['AXGroup', `Panel ${group}`]) }
            : { kind: 'text', role: 'AXTextField', label: { text: label }, help: 'Edit palette property', positional: false, section: `Panel ${group}` };
        const frame: typeof Element.Frame.Type = [
            [16 + (index % 12) * 100 + dx, 48 + Math.floor(index / 12) * 28 + dy],
            [90, 22],
        ];
        return { locator, control, frame, value: positional ? false : `${fieldOf(index)} ${index + minute}` };
    });
    return DECODE({
        build,
        container,
        kind,
        title: `${DOCUMENT_NAME} @ 100%`,
        modal: kind === 'dialog',
        layer: 0,
        size: [1220, 48 + Math.ceil(count / 12) * 28],
        opened: instant(minute),
        at: instant(minute),
        truncated: false,
        documents: [DOCUMENT, pathToFileURL(DOCUMENT).href],
        conditions: [{ _tag: 'documents', held: true }, { _tag: 'modal' }],
        controls: Record.fromIterableWith(rows, ({ locator, control }) => [locator, control]),
        layout: Record.fromIterableWith(rows, ({ locator, frame }) => [locator, frame]),
        values: Record.fromIterableWith(rows, ({ locator, value }) => [locator, value]),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/macos-automation InterfaceMap observation and positional pairing', () => {
    it.for(Record.keys(REGIMES))('%s observation across 120, 1000, and 5000 controls', async (regime, { bench }) => {
        const { build, minute, suffix } = REGIMES[regime];
        const cold = minute === 0;
        const rows = Array.map(SCENARIOS, (scenario) => {
            const { count, container } = scenario;
            const initial = observation(scenario, 'cold');
            const [, baseline] = InterfaceMap.empty.observe(initial, USER);
            const read = regime === 'cold' ? initial : observation(scenario, regime);
            const previous = regime === 'cold' ? InterfaceMap.empty : baseline;
            return [
                BenchmarkCase.sync(bench, `interface-map.observe ${regime} ${count} controls`, {
                    work: () => previous.observe(read, USER),
                    validate: ([changes, map]) => {
                        const entry = pipe(map.containers, Record.get(container), Option.getOrThrow);
                        const { controls } = entry;
                        const counts = Array.groupBy(changes, Struct.get('_tag'));
                        const matched = Array.countBy(
                            Array.makeBy(count, (index) => index),
                            (index) =>
                                Option.exists(
                                    Record.get(controls, locatorOf(index, regime)),
                                    ({ stats, retired, label }) =>
                                        Option.contains(stats.since, INITIAL_BUILD) && Option.contains(stats.verified, build) && DateTime.toEpochMillis(stats.first) === START && stats.seen === (cold ? 1 : 2) && Option.isNone(retired) && Option.exists(label, ({ text }) => text === labelOf(index, regime, '<private>')),
                                ),
                        );
                        const relabeled = changes.flatMap((change) => (change._tag === 'Relabeled' ? [[change.at, Option.getOrThrow(change.from), Option.getOrThrow(change.to)]] : []));
                        const expectedRelabeled = Array.makeBy(count, (index) => index).flatMap((index) => (!cold && index % 17 === 0 ? [[locatorOf(index, regime), labelOf(index, 'cold', '<private>'), labelOf(index, regime, '<private>')]] : []));
                        const oldPositional = Array.makeBy(count, (index) => index).filter(isPositional);
                        const removed = oldPositional.filter((index) => !Record.has(controls, locatorOf(index, 'cold'))).length;
                        const serialized = pipe(entry, ENCODE, Formatter.formatJson);
                        return (
                            Record.size(controls) === count &&
                            matched === count &&
                            (counts.Appeared?.length ?? 0) === (cold ? count + 1 : 0) &&
                            (counts.Relabeled?.length ?? 0) === (cold ? 0 : Math.ceil(count / 17)) &&
                            (counts.Retired?.length ?? 0) === 0 &&
                            isDeepStrictEqual(relabeled, expectedRelabeled) &&
                            removed === (suffix === '' ? 0 : oldPositional.length) &&
                            !serialized.includes(USER.username) &&
                            !serialized.includes(DOCUMENT_NAME) &&
                            Option.exists(map.known, ({ build: known }) => Option.contains(known, build))
                        );
                    },
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });
});
