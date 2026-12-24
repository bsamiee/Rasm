import { once } from 'node:events';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { basename, join, relative } from 'node:path';
import { json } from 'node:stream/consumers';
import type { Task, TaskResult } from '@nx/devkit';
import { createTaskId, nxVersion } from '@nx/devkit/internal';
import plugin from '@rasm/nx-workspace';
import { TaskRecord } from '@rasm/nx-workspace/record';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Record, Schema, Struct } from 'effect';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { describe, expect, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Attributes = Schema.Array(Schema.Struct({ key: Schema.String, value: Schema.Record(Schema.String, Schema.Unknown) }));
const Resource = Schema.Struct({ attributes: Attributes });
const Points = Schema.Struct({ aggregationTemporality: Schema.Int, dataPoints: Schema.Array(Schema.Struct({ attributes: Attributes, asDouble: Schema.optionalKey(Schema.Finite), sum: Schema.optionalKey(Schema.Finite) })) });
const Metrics = Schema.Struct({ resourceMetrics: Schema.Tuple([Schema.Struct({ resource: Resource, scopeMetrics: Schema.Tuple([Schema.Struct({ metrics: Schema.Array(Schema.Struct({ name: Schema.String, unit: Schema.String, sum: Schema.optionalKey(Points), histogram: Schema.optionalKey(Points) })) })]) })]) });
const Traces = Schema.Struct({ resourceSpans: Schema.Tuple([Schema.Struct({ scopeSpans: Schema.Array(Schema.Struct({ spans: Schema.Array(Schema.Struct({ spanId: Schema.String, parentSpanId: Schema.optionalKey(Schema.String), name: Schema.String, attributes: Attributes })) })) })]) });
const Logs = Schema.Struct({ resourceLogs: Schema.Tuple([Schema.Struct({ scopeLogs: Schema.Array(Schema.Struct({ logRecords: Schema.Array(Schema.Struct({ spanId: Schema.optionalKey(Schema.String), body: Schema.Unknown, attributes: Attributes })) })) })]) });

// --- [FIXTURES] ------------------------------------------------------------------------

const read = (attributes: typeof Attributes.Type) => Record.fromEntries(attributes.map(({ key, value }) => [key, Object.values(value)[0]] as const));
const label = Schema.decodeUnknownSync(Schema.String);

const makeTask = (target: Task['target'], status: TaskResult['status'], { terminalOutput, ...details }: Partial<Task> & Pick<TaskResult, 'terminalOutput'> = {}): TaskResult => ({
    status,
    code: status === 'failure' ? 1 : 0,
    ...(terminalOutput !== undefined && { terminalOutput }),
    task: { id: createTaskId(target.project, target.target, target.configuration), target, overrides: {}, outputs: [], cache: true, ...details },
});

const it = Workspace.it
    .extend('environment', { auto: true }, ({}) => {
        Object.keys(process.env)
            .filter((name) => /^(?:GITHUB_STEP_SUMMARY$|NX_(?:DRY|INVOCATION|TASK)|OTEL_|RUSTC_WRAPPER$)/v.test(name))
            .forEach((name) => {
                vi.stubEnv(name, undefined);
            });
    })
    .extend('finish', ({ workspace }) => async (tasks: readonly TaskResult[], context: { readonly id?: string; readonly argv?: string[]; readonly startTime?: number; readonly endTime?: number } = {}, options = {}) => {
        await plugin.postTasksExecution?.(options, { id: 'run-7f3a', workspaceRoot: workspace.root, nxJsonConfiguration: {}, argv: ['node', 'nx', 'run-many'], startTime: 1000, endTime: 61_000, taskResults: Record.fromIterableWith(tasks, (entry) => [entry.task.id, entry]), ...context });
    })
    .extend('collector', async ({}, { onCleanup }) => {
        const requests = new Map<string | undefined, unknown>();
        const server = createServer((request, response) => {
            json(request)
                .then((body) => {
                    requests.set(request.url, body);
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

    it('exports nothing and writes no summary for a run without tasks', async ({ workspace, collector, finish }) => {
        const summary = join(workspace.root, 'summary.md');
        vi.stubEnv('GITHUB_STEP_SUMMARY', summary);
        await finish([]);

        expect([collector.size, existsSync(summary)]).toStrictEqual([0, false]);
    });

    it('exports delta metrics by outcome, one trace per run and a log inside the span of each failure', async ({ workspace, collector, finish }) => {
        vi.stubEnv('OTEL_RESOURCE_ATTRIBUTES', 'deployment.environment.name=ci');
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
        const [{ resource, scopeMetrics }] = Schema.decodeUnknownSync(Metrics)(collector.get('/v1/metrics')).resourceMetrics;
        const metrics = Record.fromIterableWith(scopeMetrics[0].metrics, (metric) => [metric.name, metric]);
        const values = (name: string, ...keys: readonly string[]) => {
            const { unit, sum, histogram } = metrics[name] ?? {};
            const points = sum ?? histogram;
            return { unit, temporality: points?.aggregationTemporality, points: Record.fromEntries((points?.dataPoints ?? []).map(({ attributes, asDouble, sum: total }) => [keys.map((key) => label(read(attributes)[key])).join(' '), asDouble ?? total] as const)) };
        };

        expect(read(resource.attributes)).toMatchObject({ 'service.name': 'nx', 'service.version': label(nxVersion), 'deployment.environment.name': 'ci' });
        expect(values('nx.tasks', 'nx.task.target', 'nx.task.outcome')).toStrictEqual({ unit: '{task}', temporality: 1, points: { 'build local_hit': 1, 'build local_kept': 1, 'build remote_hit': 1, 'build miss': 3, 'serve uncacheable': 1, 'test failure': 1, 'lint skipped': 1, 'watch stopped': 1, 'check miss': 1 } });
        expect(values('nx.task.duration', 'nx.task.target')).toStrictEqual({ unit: 's', temporality: 1, points: { build: 5, serve: 1.5, test: 2, check: 0 } });
        expect(values('nx.run.duration', 'nx.run.outcome')).toStrictEqual({ unit: 's', temporality: 1, points: { failure: 60 } });

        const spans = Schema.decodeUnknownSync(Traces)(collector.get('/v1/traces')).resourceSpans[0].scopeSpans.flatMap(Struct.get('spans'));
        const root = spans.find(({ name }) => name === 'nx build test');
        const children = spans.filter(({ spanId }) => spanId !== root?.spanId);
        const records = Schema.decodeUnknownSync(Logs)(collector.get('/v1/logs')).resourceLogs[0].scopeLogs.flatMap(Struct.get('logRecords'));

        expect(read(root?.attributes ?? [])).toMatchObject({ 'nx.run.id': 'run-7f3a', 'nx.run.outcome': 'failure', 'process.working_directory': workspace.root });
        expect(children.map(({ name, parentSpanId }) => [name, parentSpanId])).toStrictEqual(['build', 'build', 'build', 'build', 'serve', 'test', 'check', 'build', 'build'].map((name) => [name, root?.spanId]));
        expect(records.map(({ spanId, body, attributes }) => ({ spanId, body, ...read(attributes) }))).toMatchObject([
            { spanId: children.find(({ name }) => name === 'test')?.spanId, body: { stringValue: 'f:test failed' }, 'nx.task.project': 'f', 'nx.task.outcome': 'failure', 'nx.task.hash': 'h-fail', 'nx.task.code': 1 },
        ]);
    });

    it('writes the record of a run by rename and none for a run inside a task', async ({ workspace, finish }) => {
        const path = join(workspace.root, 'record.json');
        vi.stubEnv('NX_TASK_RECORD', path);
        await finish([makeTask({ project: 'a', target: 'build' }, 'success', { hash: 'h-build', startTime: 1000, endTime: 4000 }), makeTask({ project: 'c', target: 'lint' }, 'failure', { terminalOutput: 'lint failed' })]);
        vi.stubEnv('NX_INVOCATION_ANCESTOR_PIDS', '12345');
        await finish([], { id: 'run-nested' });

        expect(existsSync(`${path}.run-7f3a`)).toBe(false);
        expect(Schema.decodeSync(TaskRecord)(readFileSync(path, 'utf-8'))).toStrictEqual({
            id: 'run-7f3a',
            startTime: 1000,
            endTime: 61_000,
            taskResults: { 'a:build': { task: { target: { project: 'a', target: 'build' }, hash: 'h-build', startTime: 1000, endTime: 4000 }, status: 'success', code: 0 }, 'c:lint': { task: { target: { project: 'c', target: 'lint' } }, status: 'failure', code: 1, terminalOutput: 'lint failed' } },
        });
    });

    it('ends a run whose OTLP endpoint and step summary path fail', async ({ workspace, finish }) => {
        vi.stubEnv('OTEL_EXPORTER_OTLP_ENDPOINT', 'http://127.0.0.1:1');
        vi.stubEnv('GITHUB_STEP_SUMMARY', workspace.root);

        await expect(finish([makeTask({ project: 'app', target: 'build' }, 'success', { startTime: 1000, endTime: 2000 })])).resolves.toBeUndefined();
    });

    it('appends a step summary with the hit rate and the tasks by outcome', async ({ workspace, finish }) => {
        const path = join(workspace.root, 'summary.md');
        writeFileSync(path, '## Existing summary\n\n');
        vi.stubEnv('GITHUB_STEP_SUMMARY', path);
        await finish(
            [
                makeTask({ project: 'alpha', target: 'build' }, 'local-cache', { startTime: 1000, endTime: 1500 }),
                makeTask({ project: 'beta', target: 'build', configuration: 'production' }, 'remote-cache', { startTime: 1000, endTime: 3000 }),
                makeTask({ project: 'gamma', target: 'test' }, 'success', { startTime: 1000, endTime: 13_000 }),
                makeTask({ project: 'delta', target: 'serve' }, 'success', { cache: false, continuous: true, startTime: 1000, endTime: 5000 }),
                makeTask({ project: 'epsilon', target: 'lint' }, 'failure'),
            ],
            { startTime: 0, endTime: 65_000 },
        );

        expect(readFileSync(path, 'utf-8')).toBe(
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
    });

    it.for([
        ['local-cache', '<details>'],
        ['failure', '<details open>'],
    ] as const)('folds a long summary unless a task failed (%s)', async ([status, details], { workspace, finish }) => {
        const path = join(workspace.root, 'summary.md');
        vi.stubEnv('GITHUB_STEP_SUMMARY', path);
        await finish(Array.makeBy(11, (index) => makeTask({ project: `pkg-${index}`, target: 'build' }, index === 0 ? status : 'local-cache')));

        expect(readFileSync(path, 'utf-8').split('\n')).toContain(details);
    });
});
