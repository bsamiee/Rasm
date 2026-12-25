import { posix } from 'node:path';
import { assert, describe, expect, it } from '@effect/vitest';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import SwiftVersionActions from '@rasm/nx-swift/version-actions';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Record, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const FEED = 'https://updates.example.com/Viewer/appcast.xml';
const PROJECT_MANIFEST = 'Viewer.xcodeproj/project.xcproj';
const MANIFESTS = {
    'Info.plist': {
        field: '<string>1.0.0</string>',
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
    [PROJECT_MANIFEST]: {
        field: '"MARKETING_VERSION": "1.0.0"',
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

const opened = async (options: { readonly manifest: string; readonly feed?: string }, text?: string) => {
    const tree = createTreeWithEmptyWorkspace();
    const file = posix.join('packages/my-lib', options.manifest);
    Array.fromNullishOr(text).forEach((content) => {
        tree.write(file, content);
    });
    return { tree, file, actions: await Workspace.versionActions(SwiftVersionActions, { tree, graph: { nodes: { 'my-lib': { name: 'my-lib', type: 'app', data: { root: 'packages/my-lib', release: { version: { versionActionsOptions: options } } } } }, dependencies: {} }, project: 'my-lib' }) };
};

// --- [TESTS] ---------------------------------------------------------------------------

describe(SwiftVersionActions, () => {
    const initialized = Record.map(MANIFESTS, ({ text }, manifest) => opened({ manifest }, text));

    it.effect.prop(
        'writes any major.minor.patch version into each manifest, keeping rest of its text, and reads that version back',
        { manifest: Schema.Literals(Struct.keys(MANIFESTS)), parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ manifest, parts }) {
            const version = parts.join('.');
            const { field, text } = MANIFESTS[manifest];
            const { tree, file, actions } = yield* Effect.promise(() => initialized[manifest]);
            tree.write(file, text);

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(file, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [text.replace(field, field.replace('1.0.0', version)), { currentVersion: version, manifestPath: file }]);
        }),
        { arbitrary: { runs: 40, seed: 42_010 } },
    );

    it('replaces a version string whole where it holds a comment, past CRLF line breaks and a nested dictionary naming the same key', async () => {
        const nested = '\t<key>Helper</key>\n\t<dict><key>CFBundleShortVersionString</key><string>9.9.9</string></dict>\n';
        const render = (version: string) => MANIFESTS['Info.plist'].text.replace('\t<key>CFBundleName</key>\n', `${nested}\t<key>CFBundleName</key>\n`).replace(MANIFESTS['Info.plist'].field, `<string>${version}</string>`).replaceAll('\n', '\r\n');
        const { tree, file, actions } = await opened({ manifest: 'Info.plist' }, render('1.0.0<!-- the last release -->'));

        await actions.updateProjectVersion(tree, '1.1.0');

        expect(tree.read(file, 'utf-8')).toBe(render('1.1.0'));
    });

    it.each([
        { name: 'Info.plist', manifest: 'Info.plist', input: MANIFESTS['Info.plist'].text.replace('</dict>\n', '') },
        { name: 'project.xcproj', manifest: PROJECT_MANIFEST, input: MANIFESTS[PROJECT_MANIFEST].text.slice(0, -3) },
    ])('rejects a malformed $name without changing it', async ({ manifest, input }) => {
        const { tree, file, actions } = await opened({ manifest }, input);

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(`${file}: undecodable (`);
        expect(tree.read(file, 'utf-8')).toBe(input);
    });

    it('rejects a version update shadowed by a duplicate key', async () => {
        const text = MANIFESTS[PROJECT_MANIFEST].text.replace('"MARKETING_VERSION": "1.0.0",', '"MARKETING_VERSION": "1.0.0",\n    "MARKETING_VERSION": "5.5.5",');
        const { tree, file, actions } = await opened({ manifest: PROJECT_MANIFEST }, text);

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(/mismatch .*expected 1\.1\.0, actual 5\.5\.5/v);
        expect(tree.read(file, 'utf-8')).toBe(text);
    });

    it('refuses to read the version of a project.xcproj stating no MARKETING_VERSION', async () => {
        const { tree, actions } = await opened({ manifest: PROJECT_MANIFEST }, MANIFESTS[PROJECT_MANIFEST].text.replace('    "MARKETING_VERSION": "1.0.0",\n', ''));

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
        const { tree, actions } = await opened({ manifest: PROJECT_MANIFEST, feed: FEED }, MANIFESTS[PROJECT_MANIFEST].text);

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toStrictEqual(version);
    });

    it('reads no registry version and requests nothing where no feed is configured', async () => {
        const fetched = vi.spyOn(globalThis, 'fetch');
        const { tree, actions } = await opened({ manifest: PROJECT_MANIFEST }, MANIFESTS[PROJECT_MANIFEST].text);

        await expect(actions.readCurrentVersionFromRegistry(tree, {})).resolves.toBeNull();
        expect(fetched).not.toHaveBeenCalled();
    });

    it('names the missing manifest file when reading or updating an absent manifest', async () => {
        const { tree, actions } = await opened({ manifest: 'Info.plist' });

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow('packages/my-lib/Info.plist does not exist');
    });
});
