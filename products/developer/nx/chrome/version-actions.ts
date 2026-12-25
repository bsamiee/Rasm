import { joinPathFragments } from '@nx/devkit';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { WebStoreClient } from '@rasm/web-extension/web-store/client';
import { WebStoreItem } from '@rasm/web-extension/web-store/item';
import { Cause, Config, Effect, Option, Pull, Schema, SemVer } from 'effect';
import { StoreCredentials } from '#/store-credentials';

// --- [TYPES] ---------------------------------------------------------------------------

const isVersionCore = Schema.is(ExtensionManifest.fields.version);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const ChromeVersionActions = versionActions({ manifests: [ExtensionManifest.file], options: StoreCredentials, manifest: ExtensionManifest.Json })({
    readVersion: ({ manifest }) => manifest.displayVersion,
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
        function* ({ root, options, read, readText }) {
            const storePath = joinPathFragments(root, WebStoreItem.file);
            const stated = yield* readText(storePath).pipe(
                Effect.mapError(({ message }) => Cause.Done(message)),
                Effect.flatMap(NxWorkspace.decode(WebStoreItem.Json, storePath, WebStoreItem.decodeOptions)),
            );
            const itemId = yield* Effect.fromOption(Option.fromNullishOr(stated.itemId), () => Cause.Done(`${storePath} states no itemId`));
            const store = yield* Config.option(options.config).pipe(Effect.flatMap(Effect.fromOption(() => Cause.Done(`${options.credential} or ${options.publisher} not set`))), Effect.flatMap(WebStoreClient.make));
            const local = yield* Effect.option(read());
            const status = yield* store.status(itemId);
            return {
                currentVersion: local.pipe(
                    Option.filter(({ manifest: { version } }) => status.versions.includes(version)),
                    Option.match({ onNone: () => status.latestVersion, onSome: ({ manifest: { displayVersion } }) => displayVersion }),
                ),
                logText: `${WebStoreClient.dashboardUrl}: ${status.summary}`,
            };
        },
        Pull.catchDone((logText: string) => Effect.succeed({ currentVersion: null, logText })),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default ChromeVersionActions;
