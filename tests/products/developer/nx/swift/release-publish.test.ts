import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer, type RequestListener } from 'node:http';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { releasePublish } from '@rasm/nx/executors/release-publish/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter, Schema } from 'effect';
import { describe, expect, onTestFinished, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAGS = ['Other-v1.0.0', 'Relay-v1.0.0'];
const relayApp = (feedUrl: string) => ({
    '.gitignore': 'dist\n',
    'nx.json': Formatter.formatJson({ release: { groups: { apps: { projects: ['Relay'], projectsRelationship: 'independent', releaseTag: { pattern: '{projectName}-v{version}' } } } } }),
    'apps/Relay/Relay.xcodeproj/project.xcproj': `{
  "default-configuration": "Release",
  "configurations": [ { "name": "Debug" }, { "name": "Release" } ],
  "localizations": { "development": "en", "supported": [ "Base" ] },
  "files": [
    { "kind": "folder", "path": "Sources", "target-membership": [ "Relay" ] },
    { "kind": "group", "name": "Products", "children": [ { "path": "<PRODUCTS>/Relay.app", "id": "A10000000000000000000001", "type": "wrapper.application", "index": false } ] },
  ],
  "targets": [
    {
      "name": "Relay",
      "id": "A10000000000000000000002",
      "product": "Products/Relay.app",
      "product-type": "application",
      "build-phases": [ "compile-sources" ],
      "build-settings": { "PRODUCT_BUNDLE_IDENTIFIER": "example.fixture.relay", "INFOPLIST_FILE": "$(SRCROOT)/Info.plist", "INFOPLIST_KEY_SUFeedURL": "${feedUrl}" },
    },
  ],
  "build-settings": { "MACOSX_DEPLOYMENT_TARGET": "27.0", "MARKETING_VERSION": "1.0.0", "PRODUCT_NAME": "$(TARGET_NAME)", "SDKROOT": "macosx", "SWIFT_VERSION": "6.0" },
}
`,
    'apps/Relay/Relay.xcodeproj/xcshareddata/xcschemes/Relay.xcscheme': `<?xml version="1.0" encoding="UTF-8"?>\n<Scheme LastUpgradeVersion="2720" version="1.7">\n    <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">\n        <BuildActionEntries>\n            <BuildActionEntry buildForRunning="YES" buildForArchiving="YES">\n                <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A10000000000000000000002" BuildableName="Relay.app" BlueprintName="Relay" ReferencedContainer="container:Relay.xcodeproj"/>\n            </BuildActionEntry>\n        </BuildActionEntries>\n    </BuildAction>\n</Scheme>\n`,
    'apps/Relay/Info.plist': '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict/></plist>\n',
    'apps/Relay/Sources/RelayApp.swift': 'print("relay")\n',
});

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('sparkle', { auto: true }, ({}) => {
        vi.stubEnv('SPARKLE_ED_PRIVATE_KEY', 'fixture-key');
        vi.stubEnv('SPARKLE_FEED_BUCKET', 'feeds');
        vi.stubEnv('RCLONE_S3_ENDPOINT', 'https://r2.example.com');
        vi.stubEnv('RCLONE_S3_ACCESS_KEY_ID', 'key-id');
        vi.stubEnv('RCLONE_S3_SECRET_ACCESS_KEY', 'secret');
    })
    .extend('tagged', ({ workspace }) => (files: Readonly<Record<string, string>>, tags: readonly string[]) => {
        workspace
            .install(import.meta.resolve('@rasm/nx-swift/package.json'), import.meta.resolve('@rasm/nx/package.json'))
            .write(files)
            .committed(...tags);
        return workspace.graph(swiftPlugin, { outputPath: 'dist' });
    });

describe('Sparkle R2 release-publish', () => {
    test('syncs existing R2 versions into scratch, stages the versioned DMG, generates the signed appcast, and syncs back to R2', async ({ workspace, tagged }) => {
        const { port } = await serve((_, response) => {
            response.writeHead(404).end();
        });
        const feedUrl = `http://127.0.0.1:${port}/Relay/appcast.xml`;
        const graph = await tagged({ ...relayApp(feedUrl), 'dist/packages/Relay/Relay.dmg': 'dmg-bytes' }, TAGS);
        Workspace.prependPath(join(workspace.root, '.bin'), {
            rclone: String.raw`
printf '%s | %s\n' "$RCLONE_S3_PROVIDER" "$*" >> "${workspace.root}/rclone.log"
if [ "$1" = "sync" ] && [ -d "$2" ]; then
    /bin/ls "$2" | /usr/bin/sort > "${workspace.root}/uploaded-files.txt"
fi
`,
            generate_appcast: String.raw`
/bin/cat > "${workspace.root}/appcast-key.txt"
printf '%s\n' "$@" > "${workspace.root}/appcast-args.txt"
last=""
for arg in "$@"; do last="$arg"; done
printf '<rss />' > "${'$'}{last}/appcast.xml"
`,
        });

        const { success } = await workspace.execute(releasePublish, { graph, project: 'Relay', target: 'nx-release-publish', configuration: 'release' });
        const read = (file: string) => readFileSync(join(workspace.root, file), 'utf-8').trim();

        expect({
            success,
            key: read('appcast-key.txt'),
            rcloneCalls: read('rclone.log').split('\n').length,
            rcloneProvider: read('rclone.log').split('\n')[0]?.startsWith('Cloudflare | sync :s3:feeds/Relay '),
            uploaded: read('uploaded-files.txt').split('\n').toSorted(),
            args: read('appcast-args.txt').split('\n').slice(0, 5),
        }).toStrictEqual({
            success: true,
            key: 'fixture-key',
            rcloneCalls: 2,
            rcloneProvider: true,
            uploaded: ['Relay-1.0.0.dmg', 'appcast.xml'],
            args: ['--ed-key-file', '-', '--download-url-prefix', `http://127.0.0.1:${port}/Relay/`, '--auto-prune-update-files'],
        });
    });

    test('skips publishing cleanly when the live Sparkle appcast already lists the HEAD tag version', async ({ workspace, tagged, log }) => {
        const { port } = await serve((_, response) => {
            response.setHeader('content-type', 'application/xml');
            response.end('<rss><channel><item><sparkle:shortVersionString>1.0.0</sparkle:shortVersionString></item></channel></rss>');
        });
        const graph = await tagged({ ...relayApp(`http://127.0.0.1:${port}/Relay/appcast.xml`), 'dist/packages/Relay/Relay.dmg': 'dmg-bytes' }, TAGS);

        const { success } = await workspace.execute(releasePublish, { graph, project: 'Relay', target: 'nx-release-publish', configuration: 'release' });

        expect({
            success,
            logged: log.mock.calls.map((call) => String(call.at(-1))),
        }).toStrictEqual({
            success: true,
            logged: [expect.stringMatching(/already holds 1\.0\.0/u), expect.stringMatching(/skipped Relay: all release files already published at 1\.0\.0/u)],
        });
    });

    test('skips publishing cleanly when any R2 credential is absent', async ({ workspace, tagged, log }) => {
        vi.stubEnv('RCLONE_S3_ENDPOINT', '');
        const graph = await tagged({ ...relayApp('https://updates.example.com/Relay/appcast.xml'), 'dist/packages/Relay/Relay.dmg': 'dmg-bytes' }, TAGS);

        const { success } = await workspace.execute(releasePublish, { graph, project: 'Relay', target: 'nx-release-publish', configuration: 'release' });

        expect({
            success,
            logged: log.mock.calls.map((call) => String(call.at(-1))),
        }).toStrictEqual({
            success: true,
            logged: ['skipped Relay: RCLONE_S3_ENDPOINT not set'],
        });
    });

    test('previews expanded Sparkle R2 commands in dryRun mode without running rclone', async ({ workspace, tagged, log }) => {
        const { port } = await serve((_, response) => {
            response.writeHead(404).end();
        });
        const graph = await tagged({ ...relayApp(`http://127.0.0.1:${port}/Relay/appcast.xml`), 'dist/packages/Relay/Relay.dmg': 'dmg-bytes' }, TAGS);

        const { success } = await workspace.execute(releasePublish, { graph, project: 'Relay', target: 'nx-release-publish', configuration: 'release' }, { dryRun: true });
        const logged = log.mock.calls.map((call) => String(call.at(-1)));

        expect(success).toBe(true);
        expect(logged).toHaveLength(4);
        expect(logged[0]).toMatch(/^would run: rclone sync ":s3:\$\{SPARKLE_FEED_BUCKET\}\/"Relay /u);
        expect(logged[2]).toMatch(/generate_appcast --ed-key-file - --download-url-prefix/u);
    });
});
