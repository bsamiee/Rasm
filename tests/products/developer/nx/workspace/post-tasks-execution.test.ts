import { once } from 'node:events';
import { createServer } from 'node:http';
import { basename, join, relative } from 'node:path';
import { json } from 'node:stream/consumers';
import type { Task, TaskResult } from '@nx/devkit';
import { createTaskId, nxVersion } from '@nx/devkit/internal';
import plugin from '@rasm/nx-workspace';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Number, Record, Schema, Struct } from 'effect';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { describe, expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Attributes = Schema.Array(Schema.Struct({ key: Schema.String, value: Schema.Record(Schema.String, Schema.Unknown) }));
const Resource = Schema.Struct({ attributes: Attributes });
const Points = Schema.Struct({ aggregationTemporality: Schema.Int, dataPoints: Schema.Array(Schema.Struct({ attributes: Attributes, asDouble: Schema.optionalKey(Schema.Finite), sum: Schema.optionalKey(Schema.Finite) })) });
const Metrics = Schema.Struct({ resourceMetrics: Schema.Tuple([Schema.Struct({ resource: Resource, scopeMetrics: Schema.Tuple([Schema.Struct({ metrics: Schema.Array(Schema.Struct({ name: Schema.String, unit: Schema.String, sum: Schema.optionalKey(Points), histogram: Schema.optionalKey(Points) })) })]) })]) });
const Traces = Schema.Struct({ resourceSpans: Schema.Tuple([Schema.Struct({ scopeSpans: Schema.Array(Schema.Struct({ spans: Schema.Array(Schema.Struct({ spanId: Schema.String, parentSpanId: Schema.optionalKey(Schema.String), name: Schema.String, attributes: Attributes })) })) })]) });
const Logs = Schema.Struct({ resourceLogs: Schema.Tuple([Schema.Struct({ scopeLogs: Schema.Array(Schema.Struct({ logRecords: Schema.Array(Schema.Struct({ spanId: Schema.optionalKey(Schema.String), body: Schema.Unknown, attributes: Attributes })) })) })]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const label = Schema.decodeUnknownSync(Schema.String);
const read = (attributes: typeof Attributes.Type) => Record.fromEntries(attributes.map(({ key, value }) => [key, Object.values(value)[0]] as const));

// --- [FIXTURES] ------------------------------------------------------------------------

const makeTask = (target: Task['target'], status: TaskResult['status'], details: Partial<Task> = {}): TaskResult => ({ status, code: status === 'failure' ? 1 : 0, task: { id: createTaskId(target.project, target.target, target.configuration), target, overrides: {}, outputs: [], cache: true, ...details } });

const it = Workspace.it
    .extend('environment', { auto: true }, ({}) => {
        Object.keys(process.env)
            .filter((name) => /^(?:NX_(?:DRY|INVOCATION|TASK)|OTEL_|RUSTC_WRAPPER$)/v.test(name))
            .forEach((name) => {
                vi.stubEnv(name, undefined);
            });
    })
    .extend('finish', ({ workspace }) => async (tasks: readonly TaskResult[], context: { readonly argv?: string[] } = {}, options = {}) => {
        await workspace.capture(async () => plugin.postTasksExecution?.(options, { id: 'run-7f3a', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 1000, endTime: 61_000, taskResults: Record.fromIterableWith(tasks, (entry) => [entry.task.id, entry]), ...context }));
    })
    .extend('collector', async ({}, { onCleanup }) => {
        const requests = new Map<string | undefined, readonly unknown[]>();
        const server = createServer((request, response) => {
            json(request)
                .then((body) => {
                    requests.set(request.url, [...(requests.get(request.url) ?? []), body]);
                    return response.end();
                })
                .catch(() => response.destroy());
        }).listen(0, '127.0.0.1');
        await once(server, 'listening');
        onCleanup(() => {
            server.closeAllConnections();
            server.close();
        });
        const { port } = Schema.decodeUnknownSync(Schema.Struct({ port: Schema.Int }))(server.address());
        vi.stubEnv('OTEL_EXPORTER_OTLP_ENDPOINT', `http://127.0.0.1:${port}`);
        vi.stubEnv('OTEL_EXPORTER_OTLP_PROTOCOL', 'http/json');
        return requests;
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('postTasksExecution', () => {
    it.for([
        { case: 'root cache clean succeeds', configuration: 'cache', projectRoot: '.', status: 'success', overrides: {}, reset: true },
        { case: 'regular root clean succeeds', configuration: undefined, projectRoot: '.', status: 'success', overrides: {}, reset: false },
        { case: 'member cache clean succeeds', configuration: 'cache', projectRoot: 'lib', status: 'success', overrides: {}, reset: false },
        { case: 'root cache clean fails', configuration: 'cache', projectRoot: '.', status: 'failure', overrides: {}, reset: false },
        { case: 'root cache clean previews', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { 'dry-run': true }, reset: false },
        { case: 'root cache clean disables cache cleanup', configuration: 'cache', projectRoot: '.', status: 'success', overrides: { cache: false }, reset: false },
    ] as const)('resets Nx ($reset) after $case', async ({ configuration, projectRoot, status, overrides, reset }, { workspace, finish }) => {
        const marker = relative(workspace.root, NxWorkspace.dataDirectory(workspace.root, basename(nxProjectGraph)));
        workspace.install(import.meta.resolve('nx/package.json')).write({ 'package.json': '{ "name": "repo", "private": true }', 'nx.json': '{}', [marker]: '{}' });
        vi.stubEnv('NX_NATIVE_FILE_CACHE_DIRECTORY', join(workspace.root, '.cache/nx/native'));
        await finish([makeTask({ project: 'repo', target: 'purge', ...(configuration !== undefined && { configuration }) }, status, { projectRoot, overrides, cache: false })], {}, { cleanTargetName: 'purge' });

        expect(workspace.files().has(marker)).toBe(!reset);
    });

    it('exports nothing for a run without tasks', async ({ collector, finish }) => {
        await finish([]);

        expect(collector.size).toBe(0);
    });

    it('exports delta metrics by outcome, one trace per run and a log inside the span of each failure, which it leaves to Nx to print', async ({ workspace, collector, finish }) => {
        vi.stubEnv('OTEL_RESOURCE_ATTRIBUTES', 'deployment.environment.name=ci');
        const printed = vi.spyOn(console, 'log');
        await finish(
            [
                makeTask({ project: 'a', target: 'build' }, 'local-cache', { startTime: 1000, endTime: 1500 }),
                makeTask({ project: 'b', target: 'build' }, 'local-cache-kept-existing', { startTime: 1000, endTime: 1200 }),
                makeTask({ project: 'c', target: 'build' }, 'remote-cache', { startTime: 1000, endTime: 2000 }),
                makeTask({ project: 'd', target: 'build' }, 'success', { startTime: 1000, endTime: 4000 }),
                makeTask({ project: 'e', target: 'serve' }, 'success', { cache: false, startTime: 1000, endTime: 2500 }),
                makeTask({ project: 'f', target: 'test' }, 'failure', { hash: 'h-fail', startTime: 1000, endTime: 3000 }),
                makeTask({ project: 'g', target: 'lint' }, 'skipped'),
                makeTask({ project: 'h', target: 'watch' }, 'stopped', { cache: false, continuous: true, startTime: 1000, endTime: 5000 }),
                makeTask({ project: 'i', target: 'check' }, 'success', { startTime: 5000, endTime: 4000 }),
                makeTask({ project: 'k', target: 'build' }, 'success', { startTime: 2000, endTime: 5000 }),
                makeTask({ project: 'l', target: 'build' }, 'success', { startTime: 8000, endTime: 9000 }),
            ],
            { argv: ['node', 'nx', 'run-many', '-t', 'build,test'] },
        );
        const payloads = (path: string) => collector.get(path) ?? [];
        const exports = Schema.decodeUnknownSync(Schema.NonEmptyArray(Metrics))(payloads('/v1/metrics')).map(({ resourceMetrics: [payload] }) => payload);

        const metrics = Array.groupBy(
            exports.flatMap(({ scopeMetrics }) => scopeMetrics[0].metrics),
            Struct.get('name'),
        );

        const values = (name: string, ...keys: readonly string[]) => {
            const deltas = (metrics[name] ?? []).flatMap(({ unit, sum, histogram }) => Array.fromNullishOr(sum ?? histogram).map((points) => ({ unit, ...points })));
            const points = Array.groupBy(deltas.flatMap(Struct.get('dataPoints')), ({ attributes }) => keys.map((key) => label(read(attributes)[key])).join(' '));
            return { unit: deltas[0]?.unit, temporality: deltas[0]?.aggregationTemporality, points: Record.map(points, (dataPoints) => Number.sumAll(dataPoints.map((point) => point.asDouble ?? point.sum ?? 0))) };
        };

        expect(printed.mock.calls).toStrictEqual([]);
        expect(read(exports[0]?.resource.attributes ?? [])).toMatchObject({ 'service.name': 'nx', 'service.version': label(nxVersion), 'deployment.environment.name': 'ci' });
        expect(values('nx.tasks', 'nx.task.outcome')).toStrictEqual({ unit: '{task}', temporality: 1, points: { local_hit: 1, local_kept: 1, remote_hit: 1, miss: 4, uncacheable: 1, failure: 1, skipped: 1, stopped: 1 } });
        expect(metrics['nx.task.duration']).toBeUndefined();
        expect(metrics['nx.run.duration']).toBeUndefined();

        const spans = payloads('/v1/traces').flatMap((body) => Schema.decodeUnknownSync(Traces)(body).resourceSpans[0].scopeSpans.flatMap(Struct.get('spans')));
        const root = spans.find(({ name }) => name === 'nx build test');
        const children = spans.filter(({ spanId }) => spanId !== root?.spanId);
        const records = payloads('/v1/logs').flatMap((body) => Schema.decodeUnknownSync(Logs)(body).resourceLogs[0].scopeLogs.flatMap(Struct.get('logRecords')));
        const rootAttributes = read(root?.attributes ?? []);

        expect(rootAttributes).toMatchObject({ 'nx.run.outcome': 'failure', 'process.working_directory': workspace.root });
        expect(rootAttributes['process.cpu.time']).toBeGreaterThanOrEqual(0);
        expect(children.map(({ name, parentSpanId }) => [name, parentSpanId])).toStrictEqual(['build', 'build', 'build', 'build', 'serve', 'test', 'check', 'build', 'build'].map((name) => [name, root?.spanId]));
        expect(records.map(({ spanId, body, attributes }) => ({ spanId, body, ...read(attributes) }))).toMatchObject([{ spanId: children.find(({ name }) => name === 'test')?.spanId, body: { stringValue: 'f:test failed' }, 'nx.task.project': 'f', 'nx.task.outcome': 'failure', 'nx.task.hash': 'h-fail' }]);
    });

    it('ends a run whose OTLP endpoint fails', async ({ finish }) => {
        vi.stubEnv('OTEL_EXPORTER_OTLP_ENDPOINT', 'http://127.0.0.1:1');

        await expect(finish([makeTask({ project: 'app', target: 'build' }, 'success', { startTime: 1000, endTime: 2000 })])).resolves.toBeUndefined();
    });
});
