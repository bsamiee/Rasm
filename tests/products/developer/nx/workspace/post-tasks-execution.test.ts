import { once } from 'node:events';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import type { TaskResult } from '@nx/devkit';
import { isCI, nxVersion } from '@nx/devkit/internal';
import plugin from '@rasm/nx-workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Bytes, MutableList, Option, Record, Result, Schema } from 'effect';
import { ProtobufDescriptor, ProtobufDescriptorProto, ProtobufMessage } from 'effect/protobuf';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const { TYPE_BOOL, TYPE_DOUBLE, TYPE_FIXED64, TYPE_INT32, TYPE_MESSAGE, TYPE_SFIXED64, TYPE_STRING } = ProtobufDescriptorProto.FieldDescriptorProto_Type;
const { LABEL_OPTIONAL, LABEL_REPEATED } = ProtobufDescriptorProto.FieldDescriptorProto_Label;
const OTEL_ENV_KEYS: readonly string[] = [
    'OTEL_SDK_DISABLED',
    'OTEL_METRICS_EXPORTER',
    'OTEL_EXPORTER_OTLP_ENDPOINT',
    'OTEL_EXPORTER_OTLP_METRICS_ENDPOINT',
    'OTEL_EXPORTER_OTLP_PROTOCOL',
    'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL',
    'OTEL_EXPORTER_OTLP_COMPRESSION',
    'OTEL_EXPORTER_OTLP_METRICS_COMPRESSION',
    'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE',
    'OTEL_EXPORTER_OTLP_TIMEOUT',
    'OTEL_EXPORTER_OTLP_METRICS_TIMEOUT',
    'OTEL_METRIC_EXPORT_TIMEOUT',
    'OTEL_RESOURCE_ATTRIBUTES',
    'OTEL_SERVICE_NAME',
    'OTEL_SERVICE_VERSION',
    'GITHUB_STEP_SUMMARY',
];

// --- [MODELS] --------------------------------------------------------------------------

const KeyValue = Schema.Struct({ key: Schema.String, value: Schema.optionalKey(Schema.Struct({ stringValue: Schema.String })) });

const MetricsData = Schema.Struct({
    resourceMetrics: Schema.Array(
        Schema.Struct({
            resource: Schema.optionalKey(Schema.Struct({ attributes: Schema.Array(KeyValue) })),
            scopeMetrics: Schema.Array(
                Schema.Struct({
                    metrics: Schema.Array(
                        Schema.Struct({
                            name: Schema.String,
                            unit: Schema.String,
                            sum: Schema.optionalKey(
                                Schema.Struct({
                                    aggregationTemporality: Schema.Int,
                                    isMonotonic: Schema.Boolean,
                                    dataPoints: Schema.Array(Schema.Struct({ asDouble: Schema.Finite, asInt: Schema.BigInt, attributes: Schema.Array(KeyValue) })),
                                }),
                            ),
                            histogram: Schema.optionalKey(
                                Schema.Struct({
                                    aggregationTemporality: Schema.Int,
                                    dataPoints: Schema.Array(
                                        Schema.Struct({
                                            count: Schema.BigInt,
                                            sum: Schema.Finite,
                                            min: Schema.Finite,
                                            max: Schema.Finite,
                                            bucketCounts: Schema.Array(Schema.BigInt),
                                            explicitBounds: Schema.Array(Schema.Finite),
                                            attributes: Schema.Array(KeyValue),
                                        }),
                                    ),
                                }),
                            ),
                        }),
                    ),
                }),
            ),
        }),
    ),
});

const metricsRegistry = ProtobufDescriptor.make([
    {
        name: 'opentelemetry/proto/common/v1/common.proto',
        package: 'opentelemetry.proto.common.v1',
        syntax: 'proto3',
        message_type: [
            { name: 'AnyValue', field: [{ name: 'stringValue', number: 1, label: LABEL_OPTIONAL, type: TYPE_STRING }] },
            {
                name: 'KeyValue',
                field: [
                    { name: 'key', number: 1, label: LABEL_OPTIONAL, type: TYPE_STRING },
                    { name: 'value', number: 2, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.common.v1.AnyValue' },
                ],
            },
        ],
    },
    {
        name: 'opentelemetry/proto/resource/v1/resource.proto',
        package: 'opentelemetry.proto.resource.v1',
        dependency: ['opentelemetry/proto/common/v1/common.proto'],
        syntax: 'proto3',
        message_type: [{ name: 'Resource', field: [{ name: 'attributes', number: 1, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.common.v1.KeyValue' }] }],
    },
    {
        name: 'opentelemetry/proto/metrics/v1/metrics.proto',
        package: 'opentelemetry.proto.metrics.v1',
        dependency: ['opentelemetry/proto/common/v1/common.proto', 'opentelemetry/proto/resource/v1/resource.proto'],
        syntax: 'proto3',
        message_type: [
            { name: 'MetricsData', field: [{ name: 'resourceMetrics', number: 1, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.metrics.v1.ResourceMetrics' }] },
            {
                name: 'ResourceMetrics',
                field: [
                    { name: 'resource', number: 1, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.resource.v1.Resource' },
                    { name: 'scopeMetrics', number: 2, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.metrics.v1.ScopeMetrics' },
                ],
            },
            { name: 'ScopeMetrics', field: [{ name: 'metrics', number: 2, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.metrics.v1.Metric' }] },
            {
                name: 'Metric',
                field: [
                    { name: 'name', number: 1, label: LABEL_OPTIONAL, type: TYPE_STRING },
                    { name: 'unit', number: 3, label: LABEL_OPTIONAL, type: TYPE_STRING },
                    { name: 'sum', number: 7, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.metrics.v1.Sum' },
                    { name: 'histogram', number: 9, label: LABEL_OPTIONAL, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.metrics.v1.Histogram' },
                ],
            },
            {
                name: 'Sum',
                field: [
                    { name: 'dataPoints', number: 1, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.metrics.v1.NumberDataPoint' },
                    { name: 'aggregationTemporality', number: 2, label: LABEL_OPTIONAL, type: TYPE_INT32 },
                    { name: 'isMonotonic', number: 3, label: LABEL_OPTIONAL, type: TYPE_BOOL },
                ],
            },
            {
                name: 'NumberDataPoint',
                field: [
                    { name: 'asDouble', number: 4, label: LABEL_OPTIONAL, type: TYPE_DOUBLE },
                    { name: 'asInt', number: 6, label: LABEL_OPTIONAL, type: TYPE_SFIXED64 },
                    { name: 'attributes', number: 7, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.common.v1.KeyValue' },
                ],
            },
            {
                name: 'Histogram',
                field: [
                    { name: 'dataPoints', number: 1, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.metrics.v1.HistogramDataPoint' },
                    { name: 'aggregationTemporality', number: 2, label: LABEL_OPTIONAL, type: TYPE_INT32 },
                ],
            },
            {
                name: 'HistogramDataPoint',
                field: [
                    { name: 'count', number: 4, label: LABEL_OPTIONAL, type: TYPE_FIXED64 },
                    { name: 'sum', number: 5, label: LABEL_OPTIONAL, type: TYPE_DOUBLE },
                    { name: 'bucketCounts', number: 6, label: LABEL_REPEATED, type: TYPE_FIXED64 },
                    { name: 'explicitBounds', number: 7, label: LABEL_REPEATED, type: TYPE_DOUBLE },
                    { name: 'attributes', number: 9, label: LABEL_REPEATED, type: TYPE_MESSAGE, type_name: '.opentelemetry.proto.common.v1.KeyValue' },
                    { name: 'min', number: 11, label: LABEL_OPTIONAL, type: TYPE_DOUBLE },
                    { name: 'max', number: 12, label: LABEL_OPTIONAL, type: TYPE_DOUBLE },
                ],
            },
        ],
    },
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const stubOtelEnv = (overrides: Record.ReadonlyRecord<string, string | undefined>) => {
    OTEL_ENV_KEYS.forEach((key) => vi.stubEnv(key, undefined));
    Record.toEntries(overrides).forEach(([key, value]) => vi.stubEnv(key, value));
};

const decodeMetrics = (body: Uint8Array) => {
    const message = Option.getOrThrow(Option.fromUndefinedOr(Result.getOrThrow(metricsRegistry).getMessage('opentelemetry.proto.metrics.v1.MetricsData')));
    return Schema.decodeUnknownSync(MetricsData)(Result.getOrThrow(ProtobufMessage.decode(message)(body)));
};

const attributesOf = (items: readonly typeof KeyValue.Type[]): Record.ReadonlyRecord<string, string> => Record.fromEntries(items.map(({ key, value }) => [key, value?.stringValue ?? ''] as const));

const makeTask = ({
    project,
    target,
    configuration,
    status,
    cache = true,
    continuous,
    startTime,
    endTime,
}: {
    readonly project: string;
    readonly target: string;
    readonly configuration?: string | undefined;
    readonly status: TaskResult['status'];
    readonly cache?: boolean | undefined;
    readonly continuous?: boolean | undefined;
    readonly startTime?: number | undefined;
    readonly endTime?: number | undefined;
}): TaskResult => ({
    status,
    code: status === 'failure' ? 1 : 0,
    task: {
        id: configuration === undefined ? `${project}:${target}` : `${project}:${target}:${configuration}`,
        target: { project, target, ...(configuration !== undefined && { configuration }) },
        overrides: {},
        outputs: [],
        cache,
        ...(continuous !== undefined && { continuous }),
        ...(startTime !== undefined && { startTime }),
        ...(endTime !== undefined && { endTime }),
    },
});

const startCollector = async () => {
    const requests = MutableList.make<{ readonly method: string | undefined; readonly contentType: string | undefined; readonly body: Uint8Array }>();
    const server = createServer((request, response) => {
        const chunks = MutableList.make<Uint8Array>();
        request.on('data', (chunk: Uint8Array) => MutableList.append(chunks, chunk));
        request.on('end', () => {
            MutableList.append(requests, { method: request.method, contentType: request.headers['content-type'], body: Bytes.concat(MutableList.toArray(chunks)) });
            response.writeHead(200);
            response.end();
        });
    }).listen(0, '127.0.0.1');
    await once(server, 'listening');
    const { port } = Schema.decodeUnknownSync(Schema.Struct({ port: Schema.Int }))(server.address());
    return {
        requests,
        url: `http://127.0.0.1:${port}/opentelemetry/v1/metrics`,
        [Symbol.asyncDispose]: () => {
            const closed = server[Symbol.asyncDispose]();
            server.closeAllConnections();
            return closed;
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('postTasksExecution', () => {
    it.for([
        { case: 'root cache clean succeeds', configuration: 'cache', projectRoot: '.', status: 'success', overrides: {}, reset: true },
        { case: 'regular root clean succeeds', configuration: undefined, projectRoot: '.', status: 'success', overrides: {}, reset: false },
        { case: 'member cache clean succeeds', configuration: 'cache', projectRoot: 'lib', status: 'success', overrides: {}, reset: false },
        { case: 'root cache clean fails', configuration: 'cache', projectRoot: '.', status: 'failure', overrides: {}, reset: false },
        { case: 'root cache clean previews', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { 'dry-run': true }, reset: false },
        { case: 'root cache clean disables cache cleanup', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { cache: false }, reset: false },
    ] as const)('resets Nx ($reset) after $case', async ({ configuration, projectRoot, status, overrides, reset }, { workspace }) => {
        const data = '.nx/workspace-data';
        const marker = `${data}/project-graph.json`;
        workspace.install(import.meta.resolve('nx/package.json')).write({ 'package.json': '{ "name": "repo", "private": true }', 'nx.json': '{}', [marker]: '{}' });
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', data);
        vi.stubEnv('NX_NATIVE_FILE_CACHE_DIRECTORY', join(workspace.root, '.cache/nx/native'));
        vi.stubEnv('NX_DRY_RUN', 'false');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', GITHUB_STEP_SUMMARY: '' });

        const result: TaskResult = { status, code: status === 'success' ? 0 : 1, task: { id: 'repo:purge', target: { project: 'repo', target: 'purge', ...(configuration !== undefined && { configuration }) }, projectRoot, overrides, outputs: [], cache: false } };
        await plugin.postTasksExecution?.({ cleanTargetName: 'purge' }, { id: 'run-7f3a', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'purge', 'repo'], startTime: 1000, endTime: 61_000, taskResults: { [result.task.id]: result } });

        expect(workspace.files().has(marker)).toBe(!reset);
    });

    it('skips metrics export and step summary when taskResults is empty', async ({ workspace }) => {
        await using collector = await startCollector();
        const summaryPath = join(workspace.root, 'step-summary.md');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: collector.url, GITHUB_STEP_SUMMARY: summaryPath });

        await plugin.postTasksExecution?.({}, { id: 'run-empty', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'build'], startTime: 1000, endTime: 2000, taskResults: {} });

        expect(MutableList.toArray(collector.requests)).toHaveLength(0);
        expect(existsSync(summaryPath)).toBe(false);
    });

    it('exports delta OTLP protobuf metrics with resource precedence and full classification', async ({ workspace }) => {
        await using collector = await startCollector();
        const expectedVersion = typeof nxVersion === 'string' ? nxVersion : '';
        const tasks = [
            makeTask({ project: 'a', target: 'build', status: 'local-cache', cache: true, startTime: 1000, endTime: 1500 }),
            makeTask({ project: 'b', target: 'build', status: 'local-cache-kept-existing', cache: true, startTime: 1000, endTime: 1200 }),
            makeTask({ project: 'c', target: 'build', status: 'remote-cache', cache: true, startTime: 1000, endTime: 2000 }),
            makeTask({ project: 'd', target: 'build', status: 'success', cache: true, startTime: 1000, endTime: 4000 }),
            makeTask({ project: 'e', target: 'serve', status: 'success', cache: false, startTime: 1000, endTime: 2500 }),
            makeTask({ project: 'f', target: 'test', status: 'failure', cache: true, startTime: 1000, endTime: 3000 }),
            makeTask({ project: 'g', target: 'lint', status: 'skipped', cache: true }),
            makeTask({ project: 'h', target: 'watch', status: 'stopped', cache: false, continuous: true, startTime: 1000, endTime: 5000 }),
            makeTask({ project: 'i', target: 'check', status: 'success', cache: true, startTime: 5000, endTime: 4000 }),
            makeTask({ project: 'j', target: 'typecheck', status: 'success', cache: true }),
        ];
        const taskResults = Record.fromEntries(tasks.map((entry) => [entry.task.id, entry] as const));
        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: collector.url });

        await plugin.postTasksExecution?.({}, { id: 'run-metrics', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 1000, endTime: 61_000, taskResults });

        const firstRequests = MutableList.toArray(collector.requests);
        expect(firstRequests).toHaveLength(1);
        expect({ method: firstRequests[0]?.method, contentType: firstRequests[0]?.contentType }).toStrictEqual({ method: 'POST', contentType: 'application/x-protobuf' });

        const firstPayload = decodeMetrics(firstRequests[0]?.body ?? new Uint8Array());
        const firstResource = attributesOf(firstPayload.resourceMetrics[0]?.resource?.attributes ?? []);
        expect({ serviceName: firstResource['service.name'], serviceVersion: firstResource['service.version'], environment: firstResource['deployment.environment.name'] }).toStrictEqual({
            serviceName: 'nx',
            serviceVersion: expectedVersion,
            environment: isCI() === false ? 'development' : 'ci',
        });

        const firstMetrics = Record.fromEntries((firstPayload.resourceMetrics[0]?.scopeMetrics[0]?.metrics ?? []).map((metric) => [metric.name, metric] as const));
        const taskPoints = firstMetrics['nx.tasks']?.sum?.dataPoints ?? [];
        const durationPoints = firstMetrics['nx.task.duration']?.histogram?.dataPoints ?? [];
        const runPoints = firstMetrics['nx.run.duration']?.histogram?.dataPoints ?? [];
        const reversedPoint = durationPoints.find((point) => attributesOf(point.attributes)['nx.task.project'] === 'i');

        expect(firstMetrics['nx.tasks']?.sum?.aggregationTemporality).toBe(1);
        expect(new Set(taskPoints.map((point) => attributesOf(point.attributes)['nx.task.outcome']))).toStrictEqual(new Set(['local_hit', 'remote_hit', 'miss', 'uncacheable', 'failure', 'skipped', 'stopped']));
        expect(taskPoints.some((point) => 'unit' in attributesOf(point.attributes))).toBe(false);
        expect(firstMetrics['nx.task.duration']?.histogram?.aggregationTemporality).toBe(1);
        expect(new Set(durationPoints.map((point) => attributesOf(point.attributes)['nx.task.project']))).toStrictEqual(new Set(['a', 'b', 'c', 'd', 'e', 'f', 'i']));
        expect(durationPoints.some((point) => 'unit' in attributesOf(point.attributes))).toBe(false);
        expect({ count: reversedPoint?.count, sum: reversedPoint?.sum, min: reversedPoint?.min, max: reversedPoint?.max }).toStrictEqual({ count: 1n, sum: 0, min: 0, max: 0 });
        expect(runPoints).toHaveLength(1);
        expect({ temporality: firstMetrics['nx.run.duration']?.histogram?.aggregationTemporality, outcome: attributesOf(runPoints[0]?.attributes ?? [])['nx.run.outcome'], count: runPoints[0]?.count, sum: runPoints[0]?.sum }).toStrictEqual({
            temporality: 1,
            outcome: 'failure',
            count: 1n,
            sum: 60,
        });

        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: collector.url, OTEL_RESOURCE_ATTRIBUTES: 'deployment.environment.name=production,host.name=derby' });
        await plugin.postTasksExecution?.({}, { id: 'run-override', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 1000, endTime: 2000, taskResults });

        const afterOverride = MutableList.toArray(collector.requests);
        expect(afterOverride).toHaveLength(2);
        const secondResource = attributesOf(decodeMetrics(afterOverride[1]?.body ?? new Uint8Array()).resourceMetrics[0]?.resource?.attributes ?? []);
        expect({ serviceName: secondResource['service.name'], serviceVersion: secondResource['service.version'], environment: secondResource['deployment.environment.name'], hostName: secondResource['host.name'] }).toStrictEqual({
            serviceName: 'nx',
            serviceVersion: expectedVersion,
            environment: 'production',
            hostName: 'derby',
        });
    });

    it('resolves cleanly when the OTLP endpoint and step summary path fail', async ({ workspace }) => {
        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'http://127.0.0.1:1/v1/metrics', OTEL_EXPORTER_OTLP_METRICS_TIMEOUT: '200', GITHUB_STEP_SUMMARY: workspace.root });

        const task = makeTask({ project: 'app', target: 'build', status: 'success', cache: true, startTime: 1000, endTime: 2000 });
        const outcome = await plugin.postTasksExecution?.({}, { id: 'run-resilient', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'build'], startTime: 1000, endTime: 2000, taskResults: { [task.task.id]: task } });

        expect(outcome).toBeUndefined();
    });

    it('appends a GFM step summary with hit rate, sorting, and details disclosure', async ({ workspace }) => {
        const summaryPath = join(workspace.root, 'step-summary.md');
        writeFileSync(summaryPath, '## Existing summary\n\n');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', GITHUB_STEP_SUMMARY: summaryPath });

        const mixedTasks = [
            makeTask({ project: 'alpha', target: 'build', status: 'local-cache', cache: true, startTime: 1000, endTime: 1500 }),
            makeTask({ project: 'beta', target: 'build', configuration: 'production', status: 'remote-cache', cache: true, startTime: 1000, endTime: 3000 }),
            makeTask({ project: 'gamma', target: 'test', status: 'success', cache: true, startTime: 1000, endTime: 13_000 }),
            makeTask({ project: 'delta', target: 'serve', status: 'success', cache: false, continuous: true, startTime: 1000, endTime: 5000 }),
            makeTask({ project: 'epsilon', target: 'lint', status: 'failure', cache: true }),
        ];
        await plugin.postTasksExecution?.({}, { id: 'run-summary', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 0, endTime: 65_000, taskResults: Record.fromEntries(mixedTasks.map((entry) => [entry.task.id, entry] as const)) });

        expect(readFileSync(summaryPath, 'utf-8')).toBe(
            [
                '## Existing summary',
                '',
                '### Nx · 5 tasks · 1m 5s · 67% cache hit',
                '',
                '<details open>',
                '<summary><b>Tasks</b> &nbsp; 1 failure · 1 miss · 1 uncacheable · 1 remote hit · 1 local hit</summary>',
                '',
                '| Project | Target | Outcome | Duration |',
                '|:--|:--|:--|--:|',
                '| `epsilon` | `lint` | Failure | — |',
                '| `gamma` | `test` | Miss | 12s |',
                '| `delta` | `serve` | Uncacheable | — |',
                '| `beta` | `build:production` | Remote hit | 2s |',
                '| `alpha` | `build` | Local hit | 0.5s |',
                '',
                '</details>',
                '',
            ].join('\n'),
        );

        const collapsedPath = join(workspace.root, 'collapsed-summary.md');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', GITHUB_STEP_SUMMARY: collapsedPath });
        const passingMany = Array.makeBy(11, (index) => makeTask({ project: `pkg-${String(index + 1).padStart(2, '0')}`, target: 'build', status: 'local-cache', cache: true, startTime: 1000, endTime: 2000 }));
        await plugin.postTasksExecution?.({}, { id: 'run-collapsed', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 0, endTime: 1000, taskResults: Record.fromEntries(passingMany.map((entry) => [entry.task.id, entry] as const)) });

        const collapsedSummary = readFileSync(collapsedPath, 'utf-8');
        expect(collapsedSummary).toContain('### Nx · 11 tasks · 1s · 100% cache hit');
        expect(collapsedSummary).toContain('\n<details>\n');
        expect(collapsedSummary).not.toContain('<details open>');

        const failedLargePath = join(workspace.root, 'failed-large-summary.md');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', GITHUB_STEP_SUMMARY: failedLargePath });
        const failingMany = [...Array.makeBy(10, (index) => makeTask({ project: `pkg-${String(index + 1).padStart(2, '0')}`, target: 'build', status: 'local-cache', cache: true, startTime: 1000, endTime: 2000 })), makeTask({ project: 'pkg-11', target: 'build', status: 'failure', cache: true, startTime: 1000, endTime: 2000 })];
        await plugin.postTasksExecution?.({}, { id: 'run-failed-large', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 0, endTime: 1000, taskResults: Record.fromEntries(failingMany.map((entry) => [entry.task.id, entry] as const)) });

        const failedLargeSummary = readFileSync(failedLargePath, 'utf-8');
        expect(failedLargeSummary).toContain('\n<details open>\n');
        expect(failedLargeSummary.indexOf('| `pkg-11` | `build` | Failure | 1s |')).toBeLessThan(failedLargeSummary.indexOf('| `pkg-01` | `build` | Local hit | 1s |'));
    });
});
