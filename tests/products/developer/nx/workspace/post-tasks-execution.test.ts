import { once } from 'node:events';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { basename, join, relative } from 'node:path';
import type { Task, TaskResult } from '@nx/devkit';
import { createTaskId, nxVersion } from '@nx/devkit/internal';
import plugin from '@rasm/nx-workspace';
import { TaskRecord } from '@rasm/nx/executors/remote/record';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Bytes, MutableList, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { ProtobufDescriptor, ProtobufDescriptorProto, ProtobufMessage } from 'effect/protobuf';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { describe, expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const AnyValue = Schema.Struct({ stringValue: Schema.optionalKey(Schema.String), doubleValue: Schema.optionalKey(Schema.Finite), intValue: Schema.optionalKey(Schema.Union([Schema.Finite, Schema.String])) });
const KeyValue = Schema.Struct({ key: Schema.String, value: Schema.optionalKey(AnyValue) });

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
                                    dataPoints: Schema.Array(Schema.Struct({ asDouble: Schema.optionalKey(Schema.Finite), asInt: Schema.optionalKey(Schema.Union([Schema.BigInt, Schema.Finite, Schema.String])), attributes: Schema.Array(KeyValue) })),
                                }),
                            ),
                            histogram: Schema.optionalKey(
                                Schema.Struct({
                                    aggregationTemporality: Schema.Int,
                                    dataPoints: Schema.Array(
                                        Schema.Struct({
                                            count: Schema.Union([Schema.BigInt, Schema.Finite, Schema.String]),
                                            sum: Schema.Finite,
                                            min: Schema.optionalKey(Schema.Finite),
                                            max: Schema.optionalKey(Schema.Finite),
                                            bucketCounts: Schema.Union([Schema.BigInt, Schema.Finite, Schema.String]).pipe(Schema.Array, Schema.optionalKey),
                                            explicitBounds: Schema.Finite.pipe(Schema.Array, Schema.optionalKey),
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

const TracesData = Schema.fromJsonString(
    Schema.Struct({
        resourceSpans: Schema.Array(Schema.Struct({ scopeSpans: Schema.Array(Schema.Struct({ spans: Schema.Array(Schema.Struct({ traceId: Schema.String, spanId: Schema.String, parentSpanId: Schema.optionalKey(Schema.String), name: Schema.String, attributes: KeyValue.pipe(Schema.Array, Schema.optionalKey) })) })) })),
    }),
);

const LogsData = Schema.fromJsonString(
    Schema.Struct({
        resourceLogs: Schema.Array(
            Schema.Struct({ scopeLogs: Schema.Array(Schema.Struct({ logRecords: Schema.Array(Schema.Struct({ traceId: Schema.optionalKey(Schema.String), spanId: Schema.optionalKey(Schema.String), body: Schema.optionalKey(AnyValue), attributes: KeyValue.pipe(Schema.Array, Schema.optionalKey) })) })) }),
        ),
    }),
);

const MetricsJson = Schema.fromJsonString(MetricsData);

// --- [OPERATIONS] ----------------------------------------------------------------------

const attributesOf = (items: readonly (typeof KeyValue.Type)[]): Record.ReadonlyRecord<string, string> => Record.fromEntries(items.map(({ key, value }) => [key, value?.stringValue ?? ''] as const));
const valuesOf = (items: readonly (typeof KeyValue.Type)[]): Record.ReadonlyRecord<string, string | number | undefined> => Record.fromEntries(items.map(({ key, value }) => [key, value?.stringValue ?? value?.doubleValue ?? (typeof value?.intValue === 'string' ? Number(value.intValue) : value?.intValue)] as const));
const pointTotal = ({ asDouble, asInt }: { readonly asDouble?: number | undefined; readonly asInt?: bigint | number | string | undefined }) => (asDouble ?? 0) + Number(asInt ?? 0);

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;
const { TYPE_BOOL, TYPE_DOUBLE, TYPE_FIXED64, TYPE_INT32, TYPE_MESSAGE, TYPE_SFIXED64, TYPE_STRING } = ProtobufDescriptorProto.FieldDescriptorProto_Type;
const { LABEL_OPTIONAL, LABEL_REPEATED } = ProtobufDescriptorProto.FieldDescriptorProto_Label;
const OTEL_ENV_KEYS: readonly string[] = [
    'OTEL_SDK_DISABLED',
    'OTEL_METRICS_EXPORTER',
    'OTEL_TRACES_EXPORTER',
    'OTEL_LOGS_EXPORTER',
    'OTEL_EXPORTER_OTLP_ENDPOINT',
    'OTEL_EXPORTER_OTLP_METRICS_ENDPOINT',
    'OTEL_EXPORTER_OTLP_TRACES_ENDPOINT',
    'OTEL_EXPORTER_OTLP_LOGS_ENDPOINT',
    'OTEL_EXPORTER_OTLP_PROTOCOL',
    'OTEL_EXPORTER_OTLP_METRICS_PROTOCOL',
    'OTEL_EXPORTER_OTLP_TRACES_PROTOCOL',
    'OTEL_EXPORTER_OTLP_LOGS_PROTOCOL',
    'OTEL_EXPORTER_OTLP_COMPRESSION',
    'OTEL_EXPORTER_OTLP_METRICS_COMPRESSION',
    'OTEL_EXPORTER_OTLP_TRACES_COMPRESSION',
    'OTEL_EXPORTER_OTLP_LOGS_COMPRESSION',
    'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE',
    'OTEL_EXPORTER_OTLP_TIMEOUT',
    'OTEL_EXPORTER_OTLP_METRICS_TIMEOUT',
    'OTEL_EXPORTER_OTLP_TRACES_TIMEOUT',
    'OTEL_EXPORTER_OTLP_LOGS_TIMEOUT',
    'OTEL_METRIC_EXPORT_TIMEOUT',
    'OTEL_RESOURCE_ATTRIBUTES',
    'OTEL_SERVICE_NAME',
    'OTEL_SERVICE_VERSION',
    'GITHUB_STEP_SUMMARY',
    'RUSTC_WRAPPER',
    'TRACEPARENT',
    TaskRecord.invocation,
    TaskRecord.request,
    TaskRecord.variable,
    'NX_INVOCATION_ANCESTOR_PIDS',
    'NX_TASK_TARGET_PROJECT',
    'NX_TASK_TARGET_TARGET',
    'NX_TASK_TARGET_CONFIGURATION',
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

const makeTask = (target: Task['target'], status: TaskResult['status'], details: Pick<Task, 'cache' | 'continuous' | 'hash' | 'startTime' | 'endTime'> & { readonly outputs?: string[]; readonly terminalOutput?: string }): TaskResult => {
    const { outputs = [], terminalOutput, ...taskDetails } = details;
    return { status, code: status === 'failure' ? 1 : 0, ...(terminalOutput !== undefined && { terminalOutput }), task: { id: createTaskId(target.project, target.target, target.configuration), target, overrides: {}, outputs, ...taskDetails } };
};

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
        baseUrl: `http://127.0.0.1:${port}/opentelemetry`,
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
            makeTask({ project: 'a', target: 'build' }, 'local-cache', { cache: true, startTime: 1000, endTime: 1500 }),
            makeTask({ project: 'b', target: 'build' }, 'local-cache-kept-existing', { cache: true, startTime: 1000, endTime: 1200 }),
            makeTask({ project: 'c', target: 'build' }, 'remote-cache', { cache: true, startTime: 1000, endTime: 2000 }),
            makeTask({ project: 'd', target: 'build' }, 'success', { cache: true, startTime: 1000, endTime: 4000 }),
            makeTask({ project: 'e', target: 'serve' }, 'success', { cache: false, startTime: 1000, endTime: 2500 }),
            makeTask({ project: 'f', target: 'test' }, 'failure', { cache: true, startTime: 1000, endTime: 3000 }),
            makeTask({ project: 'g', target: 'lint' }, 'skipped', { cache: true }),
            makeTask({ project: 'h', target: 'watch' }, 'stopped', { cache: false, continuous: true, startTime: 1000, endTime: 5000 }),
            makeTask({ project: 'i', target: 'check' }, 'success', { cache: true, startTime: 5000, endTime: 4000 }),
            makeTask({ project: 'j', target: 'typecheck' }, 'success', { cache: true }),
            makeTask({ project: 'k', target: 'build' }, 'success', { cache: true, startTime: 1000, endTime: 5000 }),
            makeTask({ project: 'l', target: 'build' }, 'failure', { cache: true, startTime: 8000, endTime: 9000 }),
        ];
        const taskResults = Record.fromIterableWith(tasks, (entry) => [entry.task.id, entry]);
        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: collector.url, OTEL_RESOURCE_ATTRIBUTES: 'deployment.environment.name=ci', [TaskRecord.invocation]: 'run-metrics' });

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
        const byFirst = Order.mapInput(Order.String, ([first]: readonly [string | undefined, ...unknown[]]) => first ?? '');

        expect(firstMetrics['nx.tasks']).toMatchObject({ unit: '{task}', sum: { aggregationTemporality: 1, isMonotonic: true } });
        expect(firstMetrics['nx.task.duration']).toMatchObject({ unit: 's', histogram: { aggregationTemporality: 1 } });
        expect(taskPoints.map(({ attributes, asDouble, asInt }) => [`${attributesOf(attributes)['nx.task.target']} ${attributesOf(attributes)['nx.task.outcome']}`, pointTotal({ asDouble, asInt })] as const).toSorted(byFirst)).toStrictEqual([
            ['build failure', 1],
            ['build local_hit', 1],
            ['build local_kept', 1],
            ['build miss', 2],
            ['build remote_hit', 1],
            ['check miss', 1],
            ['lint skipped', 1],
            ['serve uncacheable', 1],
            ['test failure', 1],
            ['typecheck miss', 1],
            ['watch stopped', 1],
        ]);
        expect(durationPoints.map(({ attributes, count, sum }) => [attributesOf(attributes)['nx.task.target'], count, sum] as const).toSorted(byFirst)).toStrictEqual([
            ['build', 1n, 5],
            ['check', 1n, 0],
            ['serve', 1n, 1.5],
            ['test', 1n, 2],
        ]);
        expect(runPoints).toHaveLength(1);
        expect({ temporality: firstMetrics['nx.run.duration']?.histogram?.aggregationTemporality, outcome: attributesOf(runPoints[0]?.attributes ?? [])['nx.run.outcome'], role: attributesOf(runPoints[0]?.attributes ?? [])['nx.run.role'], count: runPoints[0]?.count, sum: runPoints[0]?.sum }).toStrictEqual({
            temporality: 1,
            outcome: 'failure',
            role: 'controller',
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

    it('delivers atomic task records with expanded outputs and skips nested runs', async ({ workspace }) => {
        workspace.write({ 'dist/a.js': 'a', 'dist/a.js.map': 'm', 'dist/sub/b.js': 'b', 'stale/old.js': 'old' });
        const recordPath = join(workspace.root, 'record.json');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', [TaskRecord.variable]: recordPath });

        const tasks = [
            makeTask({ project: 'pkg-a', target: 'build' }, 'success', { cache: true, hash: 'h-build', startTime: 1000, endTime: 4000, outputs: ['dist', '!dist/*.map'] }),
            makeTask({ project: 'pkg-b', target: 'test' }, 'success', { cache: true, startTime: 4000, endTime: 5000, outputs: ['missing/out.xml'] }),
            makeTask({ project: 'pkg-c', target: 'lint' }, 'failure', { cache: true, outputs: ['stale/old.js'], terminalOutput: 'lint failed' }),
            makeTask({ project: 'pkg-d', target: 'watch' }, 'stopped', { cache: false, continuous: true, outputs: ['dist/a.js'] }),
        ];
        await plugin.postTasksExecution?.({}, { id: 'run-record', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 500, endTime: 6000, taskResults: Record.fromIterableWith(tasks, (entry) => [entry.task.id, entry]) });

        expect(existsSync(`${recordPath}.run-record`)).toBe(false);

        const decoded = Schema.decodeSync(TaskRecord.Json)(readFileSync(recordPath, 'utf-8'));

        expect({ version: decoded.version, id: decoded.id, role: TaskRecord.role(decoded.attempt), startTime: decoded.startTime, endTime: decoded.endTime }).toStrictEqual({ version: 1, id: 'run-record', role: 'controller', startTime: 500, endTime: 6000 });
        expect([...(decoded.taskResults['pkg-a:build']?.task.outputs ?? [])].toSorted()).toStrictEqual(['dist/a.js', 'dist/sub/b.js']);
        expect(decoded.taskResults['pkg-b:test']?.task.outputs).toStrictEqual([]);
        expect(decoded.taskResults['pkg-c:lint']).toMatchObject({ status: 'failure', code: 1, terminalOutput: 'lint failed', task: { outputs: [], cache: true } });
        expect(decoded.taskResults['pkg-d:watch']).toMatchObject({ status: 'stopped', task: { outputs: [], cache: false, continuous: true } });

        stubOtelEnv({ OTEL_SDK_DISABLED: 'true', [TaskRecord.variable]: recordPath, NX_INVOCATION_ANCESTOR_PIDS: '12345' });
        await plugin.postTasksExecution?.({}, { id: 'run-nested', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'build'], startTime: 7000, endTime: 8000, taskResults: {} });

        expect(Schema.decodeSync(TaskRecord.Json)(readFileSync(recordPath, 'utf-8')).id).toBe('run-record');
    });

    it('attributes worker attempts, skips selected task double-counting, and separates wall from batch time', async ({ workspace }) => {
        await using collector = await startCollector();
        const attempt = { request: 'req-origin-1', id: 'attempt-7f3a', origin: 'macbook.local', worker: 'ogden.ts.net', system: 'x64-linux', source: { base: 'aaa111', head: 'bbb222', staged: 'ccc333', working: 'ddd444' }, selected: ['a:build', 'b:build', 'c:test'] as const };
        const recordPath = join(workspace.root, 'worker-record.json');
        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_ENDPOINT: collector.baseUrl, OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json', TRACEPARENT: '00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01', [TaskRecord.request]: Schema.encodeSync(TaskRecord.Attempt)(attempt), [TaskRecord.variable]: recordPath });

        const tasks = [
            makeTask({ project: 'a', target: 'build' }, 'success', { cache: true, startTime: 10_000, endTime: 50_000 }),
            makeTask({ project: 'b', target: 'build' }, 'success', { cache: true, startTime: 10_000, endTime: 50_000 }),
            makeTask({ project: 'c', target: 'test' }, 'failure', { cache: true, hash: 'h-fail', startTime: 55_000, endTime: 60_000 }),
            makeTask({ project: 'dep', target: 'codegen' }, 'success', { cache: true, startTime: 2000, endTime: 12_000 }),
        ];
        await plugin.postTasksExecution?.({}, { id: 'run-worker', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many', '-t', 'build,test'], startTime: 0, endTime: 100_000, taskResults: Record.fromIterableWith(tasks, (entry) => [entry.task.id, entry]) });

        const requests = MutableList.toArray(collector.requests);
        const text = (body: Uint8Array) => new TextDecoder().decode(body);
        const byPath = (suffix: string) => requests.find((request) => request.path?.endsWith(suffix));

        const metricsPayload = Schema.decodeSync(MetricsJson)(text(byPath('/v1/metrics')?.body ?? new Uint8Array()));
        const metricMap = Record.fromEntries((metricsPayload.resourceMetrics[0]?.scopeMetrics[0]?.metrics ?? []).map((metric) => [metric.name, metric] as const));

        expect(Struct.keys(metricMap).toSorted()).toStrictEqual(['nx.run.duration', 'nx.task.duration', 'nx.tasks']);
        expect(metricMap['nx.tasks']?.sum?.dataPoints.map(({ attributes, asDouble, asInt }) => [`${attributesOf(attributes)['nx.task.target']} ${attributesOf(attributes)['nx.task.outcome']}`, pointTotal({ asDouble, asInt })] as const)).toStrictEqual([['codegen miss', 1]]);
        expect(metricMap['nx.task.duration']?.histogram?.dataPoints.map(({ attributes, sum }) => [attributesOf(attributes)['nx.task.target'], sum] as const)).toStrictEqual([['codegen', 10]]);
        expect(metricMap['nx.run.duration']?.histogram?.dataPoints.map(({ attributes, sum }) => [attributesOf(attributes)['nx.run.outcome'], attributesOf(attributes)['nx.run.role'], sum] as const)).toStrictEqual([['failure', 'worker', 100]]);

        const tracesPayload = Schema.decodeSync(TracesData)(text(byPath('/v1/traces')?.body ?? new Uint8Array()));
        const spans = tracesPayload.resourceSpans.flatMap(({ scopeSpans }) => scopeSpans.flatMap(({ spans: list }) => list));
        const runSpan = spans.find(({ name }) => name === 'nx build test');
        const taskSpans = spans.filter(({ spanId }) => spanId !== runSpan?.spanId);
        const failedSpan = taskSpans.find(({ name }) => name === 'test');

        expect(runSpan).toMatchObject({ traceId: '4bf92f3577b34da6a3ce929d0e0e4736', parentSpanId: '00f067aa0ba902b7' });
        expect(valuesOf(runSpan?.attributes ?? [])).toMatchObject({
            'nx.request.id': 'req-origin-1',
            'nx.run.id': 'run-worker',
            'nx.run.outcome': 'failure',
            'nx.run.role': 'worker',
            'nx.run.wall.duration': 100,
            'nx.run.occupied.duration': 53,
            'nx.run.task.duration': 95,
            'nx.attempt.id': 'attempt-7f3a',
            'nx.origin': 'macbook.local',
            'nx.worker': 'ogden.ts.net',
            'nx.worker.system': 'x64-linux',
            'nx.source.base': 'aaa111',
            'nx.source.head': 'bbb222',
            'nx.source.index': 'ccc333',
            'nx.source.id': 'ddd444',
        });
        expect(taskSpans).toHaveLength(4);
        expect(taskSpans.every(({ parentSpanId, attributes }) => parentSpanId === runSpan?.spanId && valuesOf(attributes ?? [])['nx.run.role'] === 'worker')).toBe(true);

        const logsPayload = Schema.decodeSync(LogsData)(text(byPath('/v1/logs')?.body ?? new Uint8Array()));
        const logRecords = logsPayload.resourceLogs.flatMap(({ scopeLogs }) => scopeLogs.flatMap(({ logRecords: list }) => list));

        expect(logRecords).toHaveLength(1);
        expect(logRecords[0]).toMatchObject({ traceId: '4bf92f3577b34da6a3ce929d0e0e4736', spanId: failedSpan?.spanId, body: { stringValue: 'c:test failed' } });
        expect(valuesOf(logRecords[0]?.attributes ?? [])).toMatchObject({
            'nx.request.id': 'req-origin-1',
            'nx.run.id': 'run-worker',
            'nx.run.role': 'worker',
            'nx.attempt.id': 'attempt-7f3a',
            'nx.worker': 'ogden.ts.net',
            'nx.task.project': 'c',
            'nx.task.target': 'test',
            'nx.task.outcome': 'failure',
            'nx.task.hash': 'h-fail',
            'nx.task.code': 1,
        });

        const writtenRecord = Schema.decodeSync(TaskRecord.Json)(readFileSync(recordPath, 'utf-8'));

        expect(writtenRecord.attempt).toStrictEqual(attempt);
        expect(TaskRecord.role(writtenRecord.attempt)).toBe('worker');
    });

    it('retains worker attempt and parent task attribution on nested runs', async ({ workspace }) => {
        await using collector = await startCollector();
        const attempt = { request: 'req-nested-1', id: 'attempt-nested', origin: 'macbook.local', worker: 'ogden.ts.net', system: 'x64-linux', source: { base: 'b1', head: 'h1', staged: 's1', working: 'w1' }, selected: ['parent-app:build:production'] as const };
        const recordPath = join(workspace.root, 'nested-record.json');
        stubOtelEnv({
            OTEL_SDK_DISABLED: 'false',
            OTEL_EXPORTER_OTLP_ENDPOINT: collector.baseUrl,
            OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json',
            NX_INVOCATION_ANCESTOR_PIDS: '4242',
            NX_TASK_TARGET_PROJECT: 'parent-app',
            NX_TASK_TARGET_TARGET: 'build',
            NX_TASK_TARGET_CONFIGURATION: 'production',
            [TaskRecord.request]: Schema.encodeSync(TaskRecord.Attempt)(attempt),
            [TaskRecord.variable]: recordPath,
        });

        const inner = makeTask({ project: 'inner', target: 'codegen' }, 'success', { cache: true, startTime: 1000, endTime: 3000 });
        await plugin.postTasksExecution?.({}, { id: 'run-inner-worker', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'codegen'], startTime: 500, endTime: 3500, taskResults: { [inner.task.id]: inner } });

        expect(existsSync(recordPath)).toBe(false);

        const text = (body: Uint8Array) => new TextDecoder().decode(body);
        const requests = MutableList.toArray(collector.requests);
        const workerMetrics = Schema.decodeSync(MetricsJson)(text(requests.find((request) => request.path?.endsWith('/v1/metrics'))?.body ?? new Uint8Array()));
        const workerRunPoint = workerMetrics.resourceMetrics[0]?.scopeMetrics[0]?.metrics.find(({ name }) => name === 'nx.run.duration')?.histogram?.dataPoints[0];

        expect(attributesOf(workerRunPoint?.attributes ?? [])['nx.run.role']).toBe('worker');

        const workerTraces = Schema.decodeSync(TracesData)(text(requests.find((request) => request.path?.endsWith('/v1/traces'))?.body ?? new Uint8Array()));
        const workerRunSpan = workerTraces.resourceSpans.flatMap(({ scopeSpans }) => scopeSpans.flatMap(({ spans }) => spans)).find(({ name }) => name === 'nx codegen');

        expect(valuesOf(workerRunSpan?.attributes ?? [])).toMatchObject({ 'nx.run.role': 'worker', 'nx.request.id': 'req-nested-1', 'nx.attempt.id': 'attempt-nested', 'nx.task.parent': 'parent-app:build:production' });

        stubOtelEnv({ OTEL_SDK_DISABLED: 'false', OTEL_EXPORTER_OTLP_ENDPOINT: collector.baseUrl, OTEL_EXPORTER_OTLP_PROTOCOL: 'http/json', NX_INVOCATION_ANCESTOR_PIDS: '4242', NX_TASK_TARGET_PROJECT: 'parent-app', NX_TASK_TARGET_TARGET: 'build', [TaskRecord.invocation]: 'req-controller-outer' });
        await plugin.postTasksExecution?.({}, { id: 'run-inner-controller', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'codegen'], startTime: 500, endTime: 3500, taskResults: { [inner.task.id]: inner } });

        const controllerTraceRequest = MutableList.toArray(collector.requests).findLast((request) => request.path?.endsWith('/v1/traces'));
        const controllerTraces = Schema.decodeSync(TracesData)(text(controllerTraceRequest?.body ?? new Uint8Array()));
        const controllerRunSpan = controllerTraces.resourceSpans.flatMap(({ scopeSpans }) => scopeSpans.flatMap(({ spans }) => spans)).find(({ name }) => name === 'nx codegen');

        expect(valuesOf(controllerRunSpan?.attributes ?? [])).toMatchObject({ 'nx.run.role': 'controller', 'nx.request.id': 'req-controller-outer', 'nx.task.parent': 'parent-app:build' });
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
