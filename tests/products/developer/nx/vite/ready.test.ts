import { once } from 'node:events';
import { createServer } from 'node:http';
import { BoundSocket } from 'node:net';
import plugin from '@rasm/nx-vite';
import { Workspace } from '@rasm/testing/nx/workspace';
import { describe, expect, onTestFinished } from 'vitest';

const { it } = Workspace;

// --- [OPERATIONS] ----------------------------------------------------------------------

const freePort = () => {
    using socket = new BoundSocket({ host: '127.0.0.1' });
    return socket.address().port;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.beforeEach(({ workspace }) => {
    workspace.install(import.meta.resolve('vite/package.json'));
    workspace.write({ 'package.json': '{"name":"repo","type":"module","workspaces":["apps/*"]}', 'package-lock.json': '{}', 'apps/web/package.json': '{"name":"web","type":"module"}', 'apps/web/index.html': '<!doctype html>\n' });
});

describe('readiness of the Vite servers', () => {
    it('waits for the ready signal of a config that loads an nx-ready-signal plugin', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/web/vite.config.ts': "export default { plugins: [{ name: 'nx-ready-signal', api: { nx: { readySignal: true } } }] };\n" }).graph(plugin);

        expect([workspace.ready({ graph, project: 'web', target: 'serve' })?.kind, workspace.ready({ graph, project: 'web', target: 'preview' })?.kind]).toStrictEqual(['signal', 'signal']);
    });

    it.for([
        { target: 'serve', block: 'server' },
        { target: 'preview', block: 'preview' },
    ])('counts $target ready once the port of the $block block listens, and not before', async ({ target, block }, { workspace }) => {
        const serverPort = freePort();
        const previewPort = freePort();
        const graph = await workspace.write({ 'apps/web/vite.config.ts': `export default { server: { port: ${serverPort}, strictPort: true }, preview: { port: ${previewPort}, strictPort: true } };\n` }).graph(plugin);
        const settled = workspace.poll({ graph, project: 'web', target });

        const early = await settled('200 millis');
        const bound = createServer().listen(block === 'server' ? serverPort : previewPort, '127.0.0.1');
        onTestFinished(() => {
            const closed = bound.listening ? bound[Symbol.asyncDispose]() : Promise.resolve();
            bound.closeAllConnections();
            return closed;
        });
        await once(bound, 'listening');

        expect([early, await settled('20 seconds')]).toStrictEqual([false, true]);
    });

    it('honors port and host overrides and skips probing when the server picks its port', async ({ workspace }) => {
        const graph = await workspace.write({ 'apps/web/vite.config.ts': "export default { server: { port: 0 }, preview: { port: 4410, host: '127.0.0.1' } };\n" }).graph(plugin);

        expect({
            ephemeral: workspace.ready({ graph, project: 'web', target: 'serve' }),
            overridden: workspace.ready({ graph, project: 'web', target: 'serve' }, { port: 4999 }),
            customHost: workspace.ready({ graph, project: 'web', target: 'preview' }),
            hostOverride: workspace.ready({ graph, project: 'web', target: 'preview' }, { host: 'localhost', port: 4411 }),
        }).toMatchObject({
            ephemeral: null,
            overridden: { kind: 'port', port: 4999 },
            customHost: { kind: 'port', port: 4410, host: '127.0.0.1' },
            hostOverride: { kind: 'port', port: 4411, host: 'localhost' },
        });
    });
});
