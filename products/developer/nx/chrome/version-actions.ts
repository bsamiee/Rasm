import { joinPathFragments } from '@nx/devkit';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { WebStoreClient } from '@rasm/web-extension/web-store/client';
import { WebStoreItem } from '@rasm/web-extension/web-store/item';
import { Cause, Effect, Option, Pull, Schema, SemVer } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const isVersionCore = Schema.is(ExtensionManifest.fields.version);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const ChromeVersionActions: versionActions['Class'] = versionActions({ manifests: [ExtensionManifest.file], options: WebStoreClient.Variables, decode: ({ text, file }) => NxWorkspace.decode(ExtensionManifest.Json, file)(text) })({
    readVersion: ({ manifest }) => Effect.succeed(manifest.displayVersion),
    writeVersion: Effect.fnUntraced(function* ({ text, file, manifest }, next) {
        const semver = yield* Effect.fromResult(SemVer.parse(next)).pipe(
            Effect.filterOrFail((parsed) => !SemVer.hasBuild(parsed) && isVersionCore(`${parsed.major}.${parsed.minor}.${parsed.patch}`)),
            Effect.mapError(() => new Cause.IllegalArgumentError(`${file} takes a SemVer version with no build metadata and a Chrome version core, not ${next}`)),
        );
        const stable = `${semver.major}.${semver.minor}.${semver.patch}`;
        const [major = 0, minor = 0, patch = 0, build = 0] = manifest.version.split('.').map(Number);
        const version = SemVer.isPrerelease(semver) || (build > 0 && ExtensionManifest.versionOrder(stable, manifest.version) <= 0) ? `${major}.${minor}.${patch}.${build + 1}` : stable;
        return NxWorkspace.editJson(text, [
            [['version'], version],
            [['version_name'], version === next ? undefined : next],
        ]);
    }),
    readRegistry: Effect.fnUntraced(
        function* ({ tree, root, options, read }) {
            const storePath = joinPathFragments(root, WebStoreItem.file);
            const stated = yield* Effect.fromOption(Option.fromNullishOr(tree.read(storePath, 'utf-8')), () => Cause.Done(`${storePath} does not exist`)).pipe(Effect.flatMap(NxWorkspace.decode(WebStoreItem.Json, storePath, WebStoreItem.decoding)));
            const itemId = yield* Effect.fromOption(Option.fromNullishOr(stated.itemId), () => Cause.Done(`${storePath} states no itemId`));
            const store = yield* Effect.flatMap(
                WebStoreClient.connect(options),
                Effect.fromOption(() => Cause.Done(`${options.credential} or ${options.publisher} not set`)),
            );
            const local = yield* Effect.option(read());
            const status = yield* store.status(itemId);
            return {
                currentVersion: local.pipe(
                    Option.filter(({ manifest: { version } }) => status.versions.includes(version)),
                    Option.match({ onNone: () => status.latestVersion, onSome: ({ manifest: { displayVersion } }) => displayVersion }),
                ),
                logText: `${WebStoreClient.dashboard}: ${status.summary}`,
            };
        },
        Pull.catchDone((logText: string) => Effect.succeed({ currentVersion: null, logText })),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default ChromeVersionActions;
