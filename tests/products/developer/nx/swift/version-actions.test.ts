import { once } from 'node:events';
import { createServer, type RequestListener } from 'node:http';
import { assert, describe, expect, it } from '@effect/vitest';
import type { Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import SwiftVersionActions from '@rasm/nx-swift/version-actions';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Effect, Record, Schema, Struct } from 'effect';
import { onTestFinished } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFESTS = {
    'Info.plist': {
        stated: '<string>1.0.0</string>',
        text: `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>Tool</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.0</string>
</dict>
</plist>
`,
    },
    'Viewer.xcodeproj/project.xcproj': {
        stated: '"MARKETING_VERSION": "1.0.0"',
        text: `{
  "default-configuration": "Release",
  "configurations": [
    "Debug",
    "Release",
  ],
  "localizations": {
    "development": "en",
    "supported": [
      "Base",
    ],
  },
  "files": [
    { "kind": "folder", "path": "Sources", "target-membership": [ "Viewer" ] },
  ],
  "targets": [
    {
      "name": "Viewer",
      "id": "A10000000000000000000002",
      "product-type": "application",
      "build-phases": [
        "compile-sources",
      ],
    },
  ],
  "build-settings": {
    "MARKETING_VERSION": "1.0.0",
    "PRODUCT_NAME": "$(TARGET_NAME)",
  },
}
`,
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const serve = (listener: RequestListener) => {
    const server = createServer(listener).listen(0, '127.0.0.1');
    onTestFinished(() => {
        const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
        server.closeAllConnections();
        return closed;
    });
    return once(server, 'listening').then(() => Schema.decodeUnknownPromise(Schema.Struct({ port: Schema.Int }))(server.address()));
};

const createVersionActions = (tree: Tree, versionActionsOptions: Readonly<Record<string, unknown>>) =>
    Workspace.versionActions(SwiftVersionActions, { tree, graph: { nodes: { 'my-lib': { name: 'my-lib', type: 'app', data: { root: 'packages/my-lib', release: { version: { versionActionsOptions } } } } }, dependencies: {} }, project: 'my-lib' });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(SwiftVersionActions, () => {
    const initialized = Record.mapEntries(MANIFESTS, ({ text }, manifest) => {
        const propTree = createTreeWithEmptyWorkspace();
        propTree.write(`packages/my-lib/${manifest}`, text);
        return [manifest, { propTree, actionsPromise: createVersionActions(propTree, { manifest }) }];
    });

    it.effect.prop(
        'writes any major.minor.patch version into each manifest, keeping rest of its text, and reads that version back',
        { manifest: Schema.Literals(Struct.keys(MANIFESTS)), parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ manifest, parts }) {
            const version = parts.join('.');
            const { stated, text } = MANIFESTS[manifest];
            const { propTree, actionsPromise } = initialized[manifest];
            propTree.write(`packages/my-lib/${manifest}`, text);
            const actions = yield* Effect.promise(() => actionsPromise);

            yield* Effect.promise(() => actions.updateProjectVersion(propTree, version));

            assert.deepStrictEqual([propTree.read(`packages/my-lib/${manifest}`, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(propTree))], [text.replace(stated, stated.replace('1.0.0', version)), { currentVersion: version, manifestPath: `packages/my-lib/${manifest}` }]);
        }),
        { arbitrary: { runs: 40, seed: 42_010 } },
    );

    it.each([
        { name: 'Info.plist', manifest: 'Info.plist', input: MANIFESTS['Info.plist'].text.replace('</dict>\n', '') },
        { name: 'project.xcproj', manifest: 'Viewer.xcodeproj/project.xcproj', input: MANIFESTS['Viewer.xcodeproj/project.xcproj'].text.slice(0, -3) },
    ])('rejects a malformed $name without changing it', async ({ manifest, input }) => {
        const tree = createTreeWithEmptyWorkspace();
        tree.write(`packages/my-lib/${manifest}`, input);
        const actions = await createVersionActions(tree, { manifest });

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`Cannot update packages/my-lib/${manifest}`);
        expect(tree.read(`packages/my-lib/${manifest}`, 'utf-8')).toBe(input);
    });

    it('rejects a version update shadowed by a duplicate key', async () => {
        const tree = createTreeWithEmptyWorkspace();
        const manifest = MANIFESTS['Viewer.xcodeproj/project.xcproj'].text.replace('"MARKETING_VERSION": "1.0.0",', '"MARKETING_VERSION": "1.0.0",\n    "MARKETING_VERSION": "5.5.5",');
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', manifest);
        const actions = await createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj' });

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(/^Cannot update packages\/my-lib\/Viewer\.xcodeproj\/project\.xcproj: .*rewritten/su);
        expect(tree.read('packages/my-lib/Viewer.xcodeproj/project.xcproj', 'utf-8')).toBe(manifest);
    });

    it('refuses to read the version of a project.xcproj stating no MARKETING_VERSION', async () => {
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', MANIFESTS['Viewer.xcodeproj/project.xcproj'].text.replace('    "MARKETING_VERSION": "1.0.0",\n', ''));
        const actions = await createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj' });

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(/^Cannot read the version of packages\/my-lib\/Viewer\.xcodeproj\/project\.xcproj: .*no MARKETING_VERSION/su);
    });

    it('reads the highest semver version from a Sparkle appcast RSS feed, supporting both elements and enclosure attributes', async () => {
        const { port } = await serve((_, response) => {
            response.setHeader('content-type', 'application/xml');
            response.end(`<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item><sparkle:shortVersionString>0.9.0</sparkle:shortVersionString></item>
    <item><enclosure url="https://example.com/app-1.2.0.dmg" sparkle:shortVersionString="1.2.0" /></item>
    <item><sparkle:shortVersionString>1.1.0</sparkle:shortVersionString></item>
  </channel>
</rss>`);
        });
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', MANIFESTS['Viewer.xcodeproj/project.xcproj'].text);
        const feed = `http://127.0.0.1:${port}/Viewer/appcast.xml`;
        const actions = await createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj', feed });

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toStrictEqual({ currentVersion: '1.2.0', logText: `Sparkle appcast at ${feed}` });
    });

    it('returns null from readCurrentVersionFromRegistry on HTTP 404 or when no feed is configured', async () => {
        const { port } = await serve((_, response) => {
            response.writeHead(404).end();
        });
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', MANIFESTS['Viewer.xcodeproj/project.xcproj'].text);
        const [missing, unconfigured] = await Promise.all([createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj', feed: `http://127.0.0.1:${port}/missing.xml` }), createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj' })]);

        await expect(Promise.all([missing.readCurrentVersionFromRegistry(tree, {}), unconfigured.readCurrentVersionFromRegistry(tree, {})])).resolves.toStrictEqual([null, null]);
    });

    it('names the missing manifest file when reading or updating an absent manifest', async () => {
        const tree = createTreeWithEmptyWorkspace();
        const actions = await createVersionActions(tree, { manifest: 'Info.plist' });

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow('Cannot read the version of packages/my-lib/Info.plist: file not found');
    });
});
