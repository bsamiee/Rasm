import { once } from 'node:events';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { basename, join, relative } from 'node:path';
import type { Task, TaskResult } from '@nx/devkit';
import { createTaskId, nxVersion } from '@nx/devkit/internal';
import plugin from '@rasm/nx-workspace';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Bytes, MutableList, Option, Order, Record, Result, Schema } from 'effect';
import { ProtobufDescriptor, ProtobufDescriptorProto, ProtobufMessage } from 'effect/protobuf';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { describe, expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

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
                            sum: Schema.optionalKey(Schema.Struct({ aggregationTemporality: Schema.Int, isMonotonic: Schema.Boolean, dataPoints: Schema.Array(Schema.Struct({ asDouble: Schema.Finite, asInt: Schema.BigInt, attributes: Schema.Array(KeyValue) })) })),
                            histogram: Schema.optionalKey(
                                Schema.Struct({
                                    aggregationTemporality: Schema.Int,
                                    dataPoints: Schema.Array(Schema.Struct({ count: Schema.BigInt, sum: Schema.Finite, min: Schema.Finite, max: Schema.Finite, bucketCounts: Schema.Array(Schema.BigInt), explicitBounds: Schema.Array(Schema.Finite), attributes: Schema.Array(KeyValue) })),
                                }),
                            ),
                        }),
                    ),
                }),
            ),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const attributesOf = (items: readonly (typeof KeyValue.Type)[]): Record.ReadonlyRecord<string, string> => Record.fromEntries(items.map(({ key, value }) => [key, value?.stringValue ?? ''] as const));

// --- [FIXTURES] ------------------------------------------------------------------------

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

const stubOtelEnv = (overrides: Record.ReadonlyRecord<string, string | undefined>) => {
    OTEL_ENV_KEYS.forEach((key) => {
        vi.stubEnv(key, undefined);
    });
    Record.toEntries({ OTEL_METRICS_EXPORTER: 'otlp', ...overrides }).forEach(([key, value]) => {
        vi.stubEnv(key, value);
    });
};

const decodeMetrics = (body: Uint8Array) => {
    const message = Option.getOrThrow(Option.fromUndefinedOr(Result.getOrThrow(metricsRegistry).getMessage('opentelemetry.proto.metrics.v1.MetricsData')));
    return ProtobufMessage.decode(message)(body).pipe(Result.getOrThrow, Schema.decodeUnknownSync(MetricsData));
};

const makeTask = (target: Task['target'], status: TaskResult['status'], details: Pick<Task, 'cache' | 'continuous' | 'startTime' | 'endTime'>): TaskResult => ({
    status,
    code: status === 'failure' ? 1 : 0,
    task: { id: createTaskId(target.project, target.target, target.configuration), target, overrides: {}, outputs: [], ...details },
});

const startCollector = async () => {
    const requests = MutableList.make<{ readonly method: string | undefined; readonly path: string | undefined; readonly contentType: string | undefined; readonly body: Uint8Array }>();
    const server = createServer((request, response) => {
        const chunks = MutableList.make<Uint8Array>();
        request.on('data', (chunk: Uint8Array) => MutableList.append(chunks, chunk));
        request.on('end', () => {
            MutableList.append(requests, { method: request.method, path: request.url, contentType: request.headers['content-type'], body: Bytes.concat(MutableList.toArray(chunks)) });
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

// --- [TESTS] ---------------------------------------------------------------------------

describe('postTasksExecution', () => {
    it.for([
        { case: 'root cache clean succeeds', configuration: 'cache', projectRoot: '.', status: 'success', overrides: {}, reset: true },
        { case: 'regular root clean succeeds', configuration: undefined, projectRoot: '.', status: 'success', overrides: {}, reset: false },
        { case: 'member cache clean succeeds', configuration: 'cache', projectRoot: 'lib', status: 'success', overrides: {}, reset: false },
        { case: 'root cache clean fails', configuration: 'cache', projectRoot: '.', status: 'failure', overrides: {}, reset: false },
        { case: 'root cache clean previews', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { 'dry-run': true }, reset: false },
        { case: 'root cache clean disables cache cleanup', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { cache: false }, reset: false },
    ] as const)('resets Nx ($reset) after $case', async ({ configuration, projectRoot, status, overrides, reset }, { workspace }) => {
        const marker = relative(workspace.root, NxWorkspace.dataDirectory(workspace.root, basename(nxProjectGraph)));
        workspace.install(import.meta.resolve('nx/package.json')).write({ 'package.json': '{ "name": "repo", "private": true }', 'nx.json': '{}', [marker]: '{}' });
        vi.stubEnv('NX_NATIVE_FILE_CACHE_DIRECTORY', join(workspace.root, '.cache/nx/native'));
        vi.stubEnv('NX_DRY_RUN', 'false');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', GITHUB_STEP_SUMMARY: '' });

        const target = { project: 'repo', target: 'purge', ...(configuration !== undefined && { configuration }) };
        const result: TaskResult = { status, code: status === 'success' ? 0 : 1, task: { id: createTaskId(target.project, target.target, target.configuration), target, projectRoot, overrides, outputs: [], cache: false } };
        await plugin.postTasksExecution?.({ cleanTargetName: target.target }, { id: 'run-7f3a', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', target.target, target.project], startTime: 1000, endTime: 61_000, taskResults: { [result.task.id]: result } });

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
            [makeTask({ project: 'a', target: 'build' }, 'local-cache', { cache: true, startTime: 1000, endTime: 1500 }), 'local_hit'],
            [makeTask({ project: 'b', target: 'build' }, 'local-cache-kept-existing', { cache: true, startTime: 1000, endTime: 1200 }), 'local_kept'],
            [makeTask({ project: 'c', target: 'build' }, 'remote-cache', { cache: true, startTime: 1000, endTime: 2000 }), 'remote_hit'],
            [makeTask({ project: 'd', target: 'build' }, 'success', { cache: true, startTime: 1000, endTime: 4000 }), 'miss'],
            [makeTask({ project: 'e', target: 'serve' }, 'success', { cache: false, startTime: 1000, endTime: 2500 }), 'uncacheable'],
            [makeTask({ project: 'f', target: 'test' }, 'failure', { cache: true, startTime: 1000, endTime: 3000 }), 'failure'],
            [makeTask({ project: 'g', target: 'lint' }, 'skipped', { cache: true }), 'skipped'],
            [makeTask({ project: 'h', target: 'watch' }, 'stopped', { cache: false, continuous: true, startTime: 1000, endTime: 5000 }), 'stopped'],
            [makeTask({ project: 'i', target: 'check' }, 'success', { cache: true, startTime: 5000, endTime: 4000 }), 'miss'],
            [makeTask({ project: 'j', target: 'typecheck' }, 'success', { cache: true }), 'miss'],
            [makeTask({ project: 'k', target: 'build' }, 'success', { cache: true, startTime: 1000, endTime: 5000 }), 'miss'],
            [makeTask({ project: 'l', target: 'build' }, 'failure', { cache: true, startTime: 8000, endTime: 9000 }), 'failure'],
        ] as const;
        const taskResults = Record.fromIterableWith(tasks, ([entry]) => [entry.task.id, entry]);
        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: collector.url, OTEL_RESOURCE_ATTRIBUTES: 'deployment.environment.name=ci' });

        await plugin.postTasksExecution?.({}, { id: 'run-metrics', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 1000, endTime: 61_000, taskResults });

        const firstRequests = MutableList.toArray(collector.requests);

        expect(firstRequests).toHaveLength(1);
        expect(firstRequests[0]).toMatchObject({ method: 'POST', path: '/opentelemetry/v1/metrics', contentType: 'application/x-protobuf' });

        const firstPayload = decodeMetrics(firstRequests[0]?.body ?? new Uint8Array());
        const firstResource = attributesOf(firstPayload.resourceMetrics[0]?.resource?.attributes ?? []);

        expect({ serviceName: firstResource['service.name'], serviceVersion: firstResource['service.version'], environment: firstResource['deployment.environment.name'] }).toStrictEqual({ serviceName: 'nx', serviceVersion: expectedVersion, environment: 'ci' });

        const firstMetrics = Record.fromEntries((firstPayload.resourceMetrics[0]?.scopeMetrics[0]?.metrics ?? []).map((metric) => [metric.name, metric] as const));
        const taskPoints = firstMetrics['nx.tasks']?.sum?.dataPoints ?? [];
        const durationPoints = firstMetrics['nx.task.duration']?.histogram?.dataPoints ?? [];
        const runPoints = firstMetrics['nx.run.duration']?.histogram?.dataPoints ?? [];
        const byFirst = Order.mapInput(Order.String, ([project]: readonly [string | undefined, ...unknown[]]) => project ?? '');

        expect(firstMetrics['nx.tasks']).toMatchObject({ unit: '{task}', sum: { aggregationTemporality: 1, isMonotonic: true } });
        expect(firstMetrics['nx.task.duration']).toMatchObject({ unit: 's', histogram: { aggregationTemporality: 1 } });
        expect(taskPoints.map(({ attributes }) => [attributesOf(attributes)['nx.task.project'], attributesOf(attributes)['nx.task.outcome']] as const).toSorted(byFirst)).toStrictEqual(tasks.map(([{ task }, outcome]) => [task.target.project, outcome]));
        expect(durationPoints.map(({ attributes, count, sum }) => [attributesOf(attributes)['nx.task.target'], attributesOf(attributes)['nx.task.outcome'], count, sum] as const).toSorted(byFirst)).toStrictEqual([
            ['build', 'failure', 1n, 5],
            ['check', 'miss', 1n, 0],
            ['serve', 'uncacheable', 1n, 1.5],
            ['test', 'failure', 1n, 2],
        ]);
        expect(durationPoints.every(({ attributes }) => attributesOf(attributes)['nx.task.project'] === undefined)).toBe(true);
        expect(runPoints).toHaveLength(1);
        expect({ temporality: firstMetrics['nx.run.duration']?.histogram?.aggregationTemporality, outcome: attributesOf(runPoints[0]?.attributes ?? [])['nx.run.outcome'], count: runPoints[0]?.count, sum: runPoints[0]?.sum }).toStrictEqual({ temporality: 1, outcome: 'failure', count: 1n, sum: 60 });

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

        const task = makeTask({ project: 'app', target: 'build' }, 'success', { cache: true, startTime: 1000, endTime: 2000 });
        const outcome = await plugin.postTasksExecution?.({}, { id: 'run-resilient', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'build'], startTime: 1000, endTime: 2000, taskResults: { [task.task.id]: task } });

        expect(outcome).toBeUndefined();
    });

    it('appends a GFM step summary with hit rate, sorting, and details disclosure', async ({ workspace }) => {
        const summaryPath = join(workspace.root, 'step-summary.md');
        writeFileSync(summaryPath, '## Existing summary\n\n');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', GITHUB_STEP_SUMMARY: summaryPath });

        const mixedTasks = [
            makeTask({ project: 'alpha', target: 'build' }, 'local-cache', { cache: true, startTime: 1000, endTime: 1500 }),
            makeTask({ project: 'beta', target: 'build', configuration: 'production' }, 'remote-cache', { cache: true, startTime: 1000, endTime: 3000 }),
            makeTask({ project: 'gamma', target: 'test' }, 'success', { cache: true, startTime: 1000, endTime: 13_000 }),
            makeTask({ project: 'delta', target: 'serve' }, 'success', { cache: false, continuous: true, startTime: 1000, endTime: 5000 }),
            makeTask({ project: 'epsilon', target: 'lint' }, 'failure', { cache: true }),
        ];
        await plugin.postTasksExecution?.({}, { id: 'run-summary', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 0, endTime: 65_000, taskResults: Record.fromIterableWith(mixedTasks, (entry) => [entry.task.id, entry]) });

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
        const passingMany = Array.makeBy(11, (index) => makeTask({ project: `pkg-${String(index + 1).padStart(2, '0')}`, target: 'build' }, 'local-cache', { cache: true, startTime: 1000, endTime: 2000 }));
        await plugin.postTasksExecution?.({}, { id: 'run-collapsed', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 0, endTime: 1000, taskResults: Record.fromIterableWith(passingMany, (entry) => [entry.task.id, entry]) });

        const collapsedSummary = readFileSync(collapsedPath, 'utf-8');

        expect(collapsedSummary).toContain('### Nx · 11 tasks · 1s · 100% cache hit');
        expect(collapsedSummary).toContain('\n<details>\n');
        expect(collapsedSummary).not.toContain('<details open>');

        const failedLargePath = join(workspace.root, 'failed-large-summary.md');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', GITHUB_STEP_SUMMARY: failedLargePath });
        const failingMany = Array.modifyLastNonEmpty(passingMany, ({ task }): TaskResult => ({ task, code: 1, status: 'failure' }));
        await plugin.postTasksExecution?.({}, { id: 'run-failed-large', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 0, endTime: 1000, taskResults: Record.fromIterableWith(failingMany, (entry) => [entry.task.id, entry]) });

        const failedLargeSummary = readFileSync(failedLargePath, 'utf-8');

        expect(failedLargeSummary).toContain('\n<details open>\n');
        expect(failedLargeSummary.split('\n').filter((line) => line.startsWith('| `'))).toStrictEqual(Array.rotate(passingMany, 1).map(({ task }, index) => `| \`${task.target.project}\` | \`${task.target.target}\` | ${index === 0 ? 'Failure' : 'Local hit'} | 1s |`));
    });
});
