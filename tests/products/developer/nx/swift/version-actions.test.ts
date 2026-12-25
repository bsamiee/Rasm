import { assert, describe, expect, it } from '@effect/vitest';
import type { Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import SwiftVersionActions from '@rasm/nx-swift/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Effect, Record, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const FEED = 'https://updates.example.com/Viewer/appcast.xml';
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

const createVersionActions = (tree: Tree, versionActionsOptions: Readonly<Record<string, unknown>>) =>
    Workspace.versionActions(SwiftVersionActions, { tree, graph: { nodes: { 'my-lib': { name: 'my-lib', type: 'app', data: { root: 'packages/my-lib', release: { version: { versionActionsOptions } } } } }, dependencies: {} }, project: 'my-lib' });

// --- [TESTS] ---------------------------------------------------------------------------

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

    it('replaces a version string whole where it holds a comment, past CRLF line breaks and a nested dictionary naming the same key', async () => {
        const nested = '\t<key>Helper</key>\n\t<dict><key>CFBundleShortVersionString</key><string>9.9.9</string></dict>\n';
        const written = (version: string) => MANIFESTS['Info.plist'].text.replace('\t<key>CFBundleName</key>\n', `${nested}\t<key>CFBundleName</key>\n`).replace(MANIFESTS['Info.plist'].stated, `<string>${version}</string>`).replaceAll('\n', '\r\n');
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Info.plist', written('1.0.0<!-- the last release -->'));
        const actions = await createVersionActions(tree, { manifest: 'Info.plist' });

        await actions.updateProjectVersion(tree, '1.1.0');

        expect(tree.read('packages/my-lib/Info.plist', 'utf-8')).toBe(written('1.1.0'));
    });

    it.each([
        { name: 'Info.plist', manifest: 'Info.plist', input: MANIFESTS['Info.plist'].text.replace('</dict>\n', '') },
        { name: 'project.xcproj', manifest: 'Viewer.xcodeproj/project.xcproj', input: MANIFESTS['Viewer.xcodeproj/project.xcproj'].text.slice(0, -3) },
    ])('rejects a malformed $name without changing it', async ({ manifest, input }) => {
        const tree = createTreeWithEmptyWorkspace();
        tree.write(`packages/my-lib/${manifest}`, input);
        const actions = await createVersionActions(tree, { manifest });

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`packages/my-lib/${manifest}: undecodable (`);
        expect(tree.read(`packages/my-lib/${manifest}`, 'utf-8')).toBe(input);
    });

    it('rejects a version update shadowed by a duplicate key', async () => {
        const tree = createTreeWithEmptyWorkspace();
        const manifest = MANIFESTS['Viewer.xcodeproj/project.xcproj'].text.replace('"MARKETING_VERSION": "1.0.0",', '"MARKETING_VERSION": "1.0.0",\n    "MARKETING_VERSION": "5.5.5",');
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', manifest);
        const actions = await createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj' });

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(/mismatch .*expected 1\.1\.0, actual 5\.5\.5/v);
        expect(tree.read('packages/my-lib/Viewer.xcodeproj/project.xcproj', 'utf-8')).toBe(manifest);
    });

    it('refuses to read the version of a project.xcproj stating no MARKETING_VERSION', async () => {
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', MANIFESTS['Viewer.xcodeproj/project.xcproj'].text.replace('    "MARKETING_VERSION": "1.0.0",\n', ''));
        const actions = await createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj' });

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(/^packages\/my-lib\/Viewer\.xcodeproj\/project\.xcproj: undecodable .*no MARKETING_VERSION/sv);
    });

    it.each([
        {
            case: 'the highest version an appcast lists by element or enclosure attribute',
            response: new Response(
                '<?xml version="1.0" encoding="utf-8"?>\n<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><sparkle:shortVersionString>0.9.0</sparkle:shortVersionString></item><item><enclosure url="https://example.com/app-1.2.0.dmg" sparkle:shortVersionString="1.2.0" /></item><item><sparkle:shortVersionString>1.1.0</sparkle:shortVersionString></item></channel></rss>',
                { headers: { 'content-type': 'application/xml' } },
            ),
            version: { currentVersion: '1.2.0', logText: `Sparkle appcast at ${FEED}` },
        },
        {
            case: 'the version of a feed binding the namespace of Sparkle to a prefix of its own',
            response: new Response('<rss version="2.0" xmlns:update="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><enclosure url="https://example.com/app-1.3.0.dmg" update:shortVersionString="1.3.0" /></item></channel></rss>'),
            version: { currentVersion: '1.3.0', logText: `Sparkle appcast at ${FEED}` },
        },
        { case: 'no version from a feed answering 404, and names the feed', response: new Response(null, { status: 404 }), version: { currentVersion: null, logText: `Sparkle appcast at ${FEED}` } },
    ])('reads $case', async ({ response, version }) => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue(response);
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', MANIFESTS['Viewer.xcodeproj/project.xcproj'].text);
        const actions = await createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj', feed: FEED });

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toStrictEqual(version);
    });

    it('reads no registry version and requests nothing where no feed is configured', async () => {
        const fetched = vi.spyOn(globalThis, 'fetch');
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', MANIFESTS['Viewer.xcodeproj/project.xcproj'].text);
        const actions = await createVersionActions(tree, { manifest: 'Viewer.xcodeproj/project.xcproj' });

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toBeNull();
        expect(fetched).not.toHaveBeenCalled();
    });

    it('names the missing manifest file when reading or updating an absent manifest', async () => {
        const tree = createTreeWithEmptyWorkspace();
        const actions = await createVersionActions(tree, { manifest: 'Info.plist' });

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow('packages/my-lib/Info.plist does not exist');
    });
});
