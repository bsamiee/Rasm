import { basename, join } from 'node:path';
import { arch, platform } from 'node:process';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Option, Record, Schema, String, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXPORT_NAME = /^[^.]+\.(?<target>[^.]+)\.(?<name>.+)\.(?<metric>[^.]+)\.histogram\.samples\.tsv$/u;
const UNIT_LABEL = / \((?<label>[^()]+)\)$/u;
const METRIC_SUFFIX = /(?<!_per)_(?<suffix>[a-z]+)$/u;
const FAILED_ENTRY = /^(?<target>[^/]+)\/(?<name>.+)$/u;
const FAILED_HEADER = 'The following benchmarks failed:';
const EXPORT_NOTICE = 'Writing to ';
const DERIVED = new Set(['throughput']);
const LABELS: Record.ReadonlyRecord<string, { readonly unit?: 'ns' }> = { ns: { unit: 'ns' }, '#': {} };
const SUFFIXES: Record.ReadonlyRecord<string, { readonly budget?: 'ceiling'; readonly unit: 'ns' | 'bytes' }> = { ns: { unit: 'ns' }, bytes: { budget: 'ceiling', unit: 'bytes' } };
const METRICS: Record.ReadonlyRecord<string, { readonly budget: 'ceiling' | 'instructions'; readonly unit?: 'bytes' }> = {
    ...Struct.Record(['peakMemoryResident', 'peakMemoryResidentDelta', 'peakMemoryVirtual', 'allocatedResidentMemory', 'mallocBytesCount', 'memoryLeakedBytes', 'readBytesPhysical', 'writeBytesPhysical'], { budget: 'ceiling', unit: 'bytes' } as const),
    ...Struct.Record(['mallocCountSmall', 'mallocCountLarge', 'mallocCountTotal', 'freeCountTotal', 'mallocFreeDelta', 'memoryLeaked', 'objectAllocCount', 'retainCount', 'releaseCount', 'retainReleaseDelta'], { budget: 'ceiling' } as const),
    instructions: { budget: 'instructions' },
};

// --- [MODELS] --------------------------------------------------------------------------

const Identity = Schema.Struct({ target: Schema.NonEmptyString, name: Schema.NonEmptyString });
const ExportName = Schema.Struct({ ...Identity.fields, metric: Schema.NonEmptyString });
const Values = Schema.NonEmptyArray(Schema.FiniteFromString);
const decodeIdentity = Schema.decodeUnknownOption(Identity);
const decodeExportName = Schema.decodeUnknownEffect(ExportName);
const decodeValues = Schema.decodeUnknownEffect(Values);
const decodeSuite = Schema.decodeUnknownEffect(Suite);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeExport = Effect.fnUntraced(
    function* (folder: string, file: string) {
        const fs = yield* FileSystem.FileSystem;
        const { target, name, metric } = yield* decodeExportName(EXPORT_NAME.exec(file)?.groups);
        const [header = '', ...lines] = (yield* fs.readFileString(join(folder, file))).split('\n');
        const labelled = yield* Effect.fromOption(Record.get(LABELS, UNIT_LABEL.exec(header)?.groups?.['label'] ?? '#'));
        const samples = yield* decodeValues(lines.filter(String.isNonEmpty));
        const { budget = 'latency', unit } = { ...SUFFIXES[METRIC_SUFFIX.exec(metric)?.groups?.['suffix'] ?? ''], ...METRICS[metric], ...labelled };
        return { target, name, metric, series: { samples, polarity: Suite.inferPolarity(metric), budget: budget === 'ceiling' && samples.every((value) => value === 0) ? ('zero-tolerance' as const) : budget, ...(unit !== undefined && { unit }) } };
    },
    (effect, folder, file) => Effect.mapError(effect, NxError.from({ _tag: 'Undecodable', files: [join(folder, file)] }, file)),
);

const failedIn = (output: readonly string[]) =>
    Array.findFirstIndex(output, String.startsWith(FAILED_HEADER)).pipe(
        Option.map((at) => Array.takeWhile(Array.dropWhile(output.slice(at + 1), String.isEmpty), (line) => String.isNonEmpty(line) && !line.startsWith(EXPORT_NOTICE))),
        Option.getOrElse(Array.empty<string>),
        Array.flatMap((line) => Option.toArray(decodeIdentity(FAILED_ENTRY.exec(line)?.groups))),
        Array.map(({ target, name }) => ({ target, name: name.replaceAll(/[ /]/gu, '_') })),
    );

const decodeRun = Effect.fnUntraced(function* ({ mode, folder, output }: { readonly mode: string; readonly folder: string; readonly output: readonly string[] }) {
    const files = (yield* NxWorkspace.list(folder)).filter((file) => !DERIVED.has(EXPORT_NAME.exec(file)?.groups?.['metric'] ?? '')).toSorted();
    const rows = yield* Effect.forEach(files, (file) => decodeExport(folder, file));
    return { mode, label: basename(folder), rows, failed: failedIn(output) };
});

const benchmarkOf = (runs: readonly Effect.Success<ReturnType<typeof decodeRun>>[], target: string, name: string) => {
    const held = runs.map(({ mode, label, rows, failed }) => ({
        mode,
        label,
        rows: rows.filter((row) => row.target === target && row.name === name),
        failed: failed.some((entry) => entry.target === target && entry.name === name),
    }));
    const metrics = Array.groupBy(
        held.flatMap(({ mode, rows }) => rows.map(({ metric, series }) => ({ mode, metric, series }))),
        Struct.get('metric'),
    );
    const faults = [
        ...held.filter(Struct.get('failed')).map(({ label }) => `failed in ${label} run`),
        ...held.filter(({ rows, failed }) => !failed && rows.length === 0).map(({ label }) => `missing from ${label} export`),
        ...Record.collect(metrics, (metric, entries) => ({ metric, modes: Array.dedupe(entries.map(Struct.get('mode'))) }))
            .filter(({ modes }) => modes.length > 1)
            .map(({ metric, modes }) => `${metric} measured in ${modes.join(' and ')} runs`),
    ];
    return {
        name,
        metrics: Record.map(metrics, (entries) => ({
            ...Array.headNonEmpty(entries).series,
            samples: entries.flatMap(({ series }) => series.samples),
            ...(entries.length > 1 && { rounds: entries.map(({ series }) => series.samples) }),
        })),
        ...(Array.isReadonlyArrayNonEmpty(faults) && { error: faults.join('; ') }),
    };
};

const decodeRuns = Effect.fnUntraced(function* (runs: readonly Parameters<typeof decodeRun>[0][], gpu?: string) {
    const decoded = yield* Effect.forEach(runs, decodeRun);
    return yield* Array.match(
        decoded.flatMap(({ rows, failed }) => [...rows, ...failed]),
        {
            onEmpty: () => Effect.fail(NxError.of({ _tag: 'Missing', expected: 'histogramSamples exports or reported failures', searched: runs.map(Struct.get('folder')) }, 'swift benchmark run')),
            onNonEmpty: (listed) =>
                Effect.forEach(Record.toEntries(Array.groupBy(listed, Struct.get('target'))), ([target, entries]) =>
                    decodeSuite({
                        ecosystem: 'swift',
                        suite: target,
                        host: { platform, arch, ...(gpu !== undefined && { gpu }) },
                        benchmarks: Array.dedupe(entries.map(Struct.get('name'))).map((name) => benchmarkOf(decoded, target, name)),
                    }).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable' }, target))),
                ),
        },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodeRuns };
