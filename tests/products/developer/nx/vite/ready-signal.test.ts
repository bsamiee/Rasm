import { once } from 'node:events';
import { createServer } from 'node:http';
import { BoundSocket } from 'node:net';
import process from 'node:process';
import { type ProjectGraph, readProjectsConfigurationFromProjectGraph } from '@nx/devkit';
import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing-nx/workspace';
import { ReadinessProbe } from 'nx/src/native';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getReadyWhen } from 'nx/src/tasks-runner/readiness/ready-when';
import { assert, describe, expect, onTestFinished } from 'vitest';

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const freePort = () => {
    using socket = new BoundSocket({ host: '127.0.0.1' });
    return socket.address().port;
};

const ready = ({ root }: Workspace, graph: ProjectGraph, target: string, overrides: Record<string, unknown> = {}) => {
    const task = createTaskGraph(graph, {}, ['web'], [target], undefined, overrides).tasks[`web:${target}`];
    assert(task);
    return getReadyWhen(task, graph, readProjectsConfigurationFromProjectGraph(graph).projects, root, process.env);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json'));
    workspace.write({ 'package.json': '{"name":"repo","type":"module","workspaces":["apps/*"]}', 'package-lock.json': '{}', 'apps/web/package.json': '{"name":"web","type":"module"}', 'apps/web/index.html': '<!doctype html>\n' });
});

describe('readiness of the Vite servers', () => {
    it('waits for the ready signal of a config that loads an nx-ready-signal plugin', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/web/vite.config.ts': "export default { plugins: [{ name: 'nx-ready-signal', api: { nx: { readySignal: true } } }] };\n" }).graph(plugin);

        expect([ready(workspace, graph, 'serve')?.kind, ready(workspace, graph, 'preview')?.kind]).toStrictEqual(['signal', 'signal']);
    });

    it.for([
        { target: 'serve', block: 'server' },
        { target: 'preview', block: 'preview' },
    ])('counts $target ready once the port of the $block block listens, and not before', async ({ target, block }, { workspace }) => {
        const serverPort = freePort();
        const previewPort = freePort();
        const graph = await workspace.write({ 'apps/web/vite.config.ts': `export default { server: { port: ${serverPort}, strictPort: true }, preview: { port: ${previewPort}, strictPort: true } };\n` }).graph(plugin);
        const stated = ready(workspace, graph, target);
        assert(stated?.kind === 'port');
        const settled = (timeout: number) => new ReadinessProbe({ ...stated, timeout }, workspace.root).wait();

        const early = await settled(200);
        const bound = createServer().listen(block === 'server' ? serverPort : previewPort, '127.0.0.1');
        onTestFinished(() => {
            const closed = bound.listening ? bound[Symbol.asyncDispose]() : Promise.resolve();
            bound.closeAllConnections();
            return closed;
        });
        await once(bound, 'listening');

        expect([early, await settled(20_000)]).toStrictEqual([false, true]);
    });

    it('honors port and host overrides and skips probing when the server picks its port', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/web/vite.config.ts': "export default { server: { port: 0 }, preview: { port: 4410, host: '127.0.0.1' } };\n" }).graph(plugin);

        expect({ ephemeral: ready(workspace, graph, 'serve'), overridden: ready(workspace, graph, 'serve', { port: 4999 }), customHost: ready(workspace, graph, 'preview'), hostOverride: ready(workspace, graph, 'preview', { host: 'localhost', port: 4411 }) }).toMatchObject({
            ephemeral: null,
            overridden: { kind: 'port', port: 4999 },
            customHost: { kind: 'port', port: 4410, host: '127.0.0.1' },
            hostOverride: { kind: 'port', port: 4411, host: 'localhost' },
        });
    });
});
