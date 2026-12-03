import { assert, describe, expect, it } from '@effect/vitest';
import type { Tree } from '@nx/devkit';
import { createTreeWithEmptyWorkspace } from '@nx/devkit/testing';
import AppleVersionActions from '@rasm/nx-apple/release/version-actions';
import { versionActions } from '@rasm/testing/nx';
import { Effect, Schema, Struct } from 'effect';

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

const createVersionActions = (tree: Tree, versionActionsOptions: Readonly<Record<string, unknown>>) => versionActions(AppleVersionActions, tree, { nodes: { 'my-lib': { name: 'my-lib', type: 'app', data: { root: 'packages/my-lib', release: { version: { versionActionsOptions } } } } }, dependencies: {} }, 'my-lib');

describe(AppleVersionActions, () => {
    it.effect.prop(
        'writes any major.minor.patch version into each manifest, keeping the rest of its text, and reads that version back',
        { manifest: Schema.Literals(Struct.keys(MANIFESTS)), parts: Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]) },
        Effect.fnUntraced(function* ({ manifest, parts }) {
            const [version, { stated, text }] = [parts.join('.'), MANIFESTS[manifest]];
            const tree = createTreeWithEmptyWorkspace();
            tree.write(`packages/my-lib/${manifest}`, text);
            const actions = yield* Effect.promise(() => createVersionActions(tree, { manifest }));

            yield* Effect.promise(() => actions.updateProjectVersion(tree, version));

            assert.deepStrictEqual([tree.read(`packages/my-lib/${manifest}`, 'utf-8'), yield* Effect.promise(() => actions.readCurrentVersionFromSourceManifest(tree))], [text.replace(stated, stated.replace('1.0.0', version)), { currentVersion: version, manifestPath: `packages/my-lib/${manifest}` }]);
        }),
        { arbitrary: { runs: 40 } },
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

        await expect(actions.updateProjectVersion(tree, '1.1.0')).rejects.toThrow(/^Cannot update packages\/my-lib\/Viewer\.xcodeproj\/project\.xcproj: .* differs from the form Xcode writes, so rewriting it would change more than MARKETING_VERSION/su);
        expect(tree.read('packages/my-lib/Viewer.xcodeproj/project.xcproj', 'utf-8')).toBe(manifest);
    });

    it.each([
        { case: 'a project.xcproj stating no MARKETING_VERSION', options: { manifest: 'Viewer.xcodeproj/project.xcproj' }, refusal: /^Cannot read the version of packages\/my-lib\/Viewer\.xcodeproj\/project\.xcproj: .*it states no MARKETING_VERSION/su },
        { case: 'versionActionsOptions naming no manifest', options: {}, refusal: /^my-lib names no manifest in its versionActionsOptions$/u },
    ])('refuses to read the version of $case', async ({ options, refusal }) => {
        const tree = createTreeWithEmptyWorkspace();
        tree.write('packages/my-lib/Viewer.xcodeproj/project.xcproj', MANIFESTS['Viewer.xcodeproj/project.xcproj'].text.replace('    "MARKETING_VERSION": "1.0.0",\n', ''));
        const actions = await createVersionActions(tree, options);

        await expect(actions.readCurrentVersionFromSourceManifest(tree)).rejects.toThrow(refusal);
    });
});
