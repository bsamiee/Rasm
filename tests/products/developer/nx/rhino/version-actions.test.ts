import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { FsTree, flushChanges } from '@nx/devkit/internal';
import plugin from '@rasm/nx-rhino';
import RhinoVersionActions from '@rasm/nx-rhino/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Schema } from 'effect';
import { describe, expect, onTestFinished } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const csproj = ({ version, targetExt = '.rhp', extra = '' }: { readonly version?: string; readonly targetExt?: string; readonly extra?: string } = {}) =>
    `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <TargetExt>${targetExt}</TargetExt>\n    <IsPublishable>true</IsPublishable>\n${version === undefined ? '' : `    <Version>${version}</Version>\n`}  </PropertyGroup>\n${extra}</Project>\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(RhinoVersionActions, () => {
    it('reads and writes Version in .csproj and reads published Yak distributions from the Yak HTTP API', async ({ workspace }) => {
        const routes = new Map([
            [
                '/versions/Arches',
                Formatter.formatJson([
                    { version: '0.1.0', distributions: [{ filename: 'arches-0.1.0-rh9_0-mac.yak' }] },
                    { version: '0.2.0-alpha.2', distributions: [{ filename: 'arches-0.2.0-alpha.2-rh9_0-mac.yak' }] },
                ]),
            ],
        ]);
        const server = createServer((request, response) => {
            const body = routes.get(request.url ?? '');
            response.writeHead(body === undefined ? 404 : 200, { 'content-type': 'application/json' }).end(body);
        }).listen(0, '127.0.0.1');
        onTestFinished(() => {
            const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
            server.closeAllConnections();
            return closed;
        });
        await once(server, 'listening');
        const { port } = await Schema.decodeUnknownPromise(Schema.Struct({ port: Schema.Int }))(server.address());
        const source = `http://127.0.0.1:${port}`;
        const graph = await workspace.write({ 'apps/Arches/Arches.csproj': `\uFEFF${csproj({ version: '0.2.0-alpha.2' })}`, 'apps/Missing/Missing.csproj': csproj({ version: '0.1.0' }) }).graph(plugin, { yakSource: `${source}///` });
        const tree = new FsTree(workspace.root, false);
        const arches = await Workspace.versionActions(RhinoVersionActions, { tree, graph, project: 'Arches' });
        const missing = await Workspace.versionActions(RhinoVersionActions, { tree, graph, project: 'Missing' });
        const [disk, latest, matchedFile, unmatchedFile, notFound] = await Promise.all([
            arches.readCurrentVersionFromSourceManifest(tree),
            arches.readCurrentVersionFromRegistry(tree, {}),
            arches.readCurrentVersionFromRegistry(tree, { file: String.raw`out\ARCHES-0.1.0-RH9_0-MAC.YAK` }),
            arches.readCurrentVersionFromRegistry(tree, { file: 'out/arches-0.1.0-rh9_0-win.yak' }),
            missing.readCurrentVersionFromRegistry(tree, {}),
        ]);
        await arches.updateProjectVersion(tree, '0.3.0');
        flushChanges(workspace.root, tree.listChanges());

        expect({ disk: disk?.currentVersion, written: readFileSync(join(workspace.root, 'apps/Arches/Arches.csproj'), 'utf-8').includes('<Version>0.3.0</Version>'), latest: latest?.currentVersion, matchedFile: matchedFile?.currentVersion, unmatchedFile, notFound }).toStrictEqual({
            disk: '0.2.0-alpha.2',
            written: true,
            latest: '0.2.0-alpha.2',
            matchedFile: '0.1.0',
            unmatchedFile: null,
            notFound: null,
        });
    });
});
