import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import swiftPlugin from '@rasm/nx-swift';
import { releasePublish } from '@rasm/nx/executors/release-publish/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '@rasm/test-nx-swift/xcode-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const FEED = 'https://updates.example.com/Relay/appcast.xml';

const it = test
    .extend('credentials', { auto: true }, ({}) => {
        vi.stubEnv('SPARKLE_ED_PRIVATE_KEY', 'signing-key');
        vi.stubEnv('SPARKLE_REMOTE', ':s3:feeds');
        vi.stubEnv('RCLONE_S3_PROVIDER', 'Cloudflare');
    })
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('released', async ({ installed, application, plist }) => {
        installed
            .write({
                '.gitignore': 'dist\n',
                'nx.json': Formatter.formatJson({ release: { groups: { apps: { projects: ['Relay'], projectsRelationship: 'independent', releaseTag: { pattern: '{projectName}-v{version}' } } } } }),
                ...application('apps/Relay/Relay.xcodeproj', { project: { 'build-settings': { MACOSX_DEPLOYMENT_TARGET: '27.0', MARKETING_VERSION: '1.0.0' } }, target: { 'build-settings': { PRODUCT_BUNDLE_IDENTIFIER: 'example.relay', INFOPLIST_FILE: '$(SRCROOT)/Info.plist', INFOPLIST_KEY_SUFeedURL: FEED } } }),
                'apps/Relay/Info.plist': plist({}),
                'apps/Relay/Sources/RelayApp.swift': 'print("relay")\n',
                'dist/packages/Relay/Relay.dmg': 'dmg-bytes',
            })
            .committed('Other-v1.0.0', 'Relay-v1.0.0');
        const graph = await installed.graph(swiftPlugin, { outputPath: 'dist' });
        return () => installed.execute(releasePublish, { graph, project: 'Relay', target: 'nx-release-publish', configuration: 'release' });
    });

// --- [TESTS] ---------------------------------------------------------------------------

describe('Sparkle feeds through nx-release-publish', () => {
    it('syncs the versions on the remote into scratch, stages the versioned disk image, signs a new appcast with the key it reads from the environment, and syncs back', async ({ workspace, released }) => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(null, { status: 404 }));
        workspace.commands({
            rclone: String.raw`
printf '%s | %s\n' "$RCLONE_S3_PROVIDER" "$*" >> "${workspace.root}/rclone.log"
[ "$1" = sync ] && [ -d "$2" ] && /bin/ls "$2" > "${workspace.root}/uploaded.txt"
exit 0
`,
            generate_appcast: String.raw`
/bin/cat > "${workspace.root}/appcast-key.txt"
printf '%s\n' "$@" > "${workspace.root}/appcast-args.txt"
for last; do :; done
printf '<rss />' > "$last/appcast.xml"
`,
        });

        const { success } = await released();
        const read = (file: string) => readFileSync(join(workspace.root, file), 'utf-8').trim().split('\n');

        expect({ success, key: read('appcast-key.txt'), calls: read('rclone.log'), uploaded: read('uploaded.txt').toSorted(), prefix: read('appcast-args.txt').slice(0, 5) }).toStrictEqual({
            success: true,
            key: ['signing-key'],
            calls: [expect.stringMatching(/^Cloudflare \| sync :s3:feeds\/Relay /v), expect.stringMatching(/^Cloudflare \| sync .+ :s3:feeds\/Relay$/v)],
            uploaded: ['Relay-1.0.0.dmg', 'appcast.xml'],
            prefix: ['--ed-key-file', '-', '--download-url-prefix', new URL('.', FEED).href, '--auto-prune-update-files'],
        });
    });

    it('skips publishing where the live appcast already lists the version of the HEAD tag', async ({ workspace, released, log }) => {
        vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><sparkle:shortVersionString>1.0.0</sparkle:shortVersionString></item></channel></rss>', { headers: { 'content-type': 'application/xml' } }));
        workspace.commands({ rclone: 'exit 1', generate_appcast: 'exit 1' });

        await expect(released()).resolves.toMatchObject({ success: true });
        expect(log).toHaveBeenCalledWith(expect.stringMatching(/^skipped .+: registry already holds 1\.0\.0 \(Sparkle appcast at https:\/\/updates\.example\.com\/Relay\/appcast\.xml\)/v));
    });

    it.for(['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_REMOTE'])('refuses publishing without reading the feed where %s is unset', async (credential, { workspace, released }) => {
        const fetched = vi.spyOn(globalThis, 'fetch');
        vi.stubEnv(credential, undefined);
        workspace.commands({ rclone: 'exit 1', generate_appcast: 'exit 1' });

        await expect(released()).rejects.toSatisfy(matchError(new RegExp(`${credential} not set`, 'v')));
        expect(fetched).not.toHaveBeenCalled();
    });
});
