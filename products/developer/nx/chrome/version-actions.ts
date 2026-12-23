import { resolve } from 'node:path';
import { joinPathFragments } from '@nx/devkit';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Listing } from '@rasm/web-extension/listing';
import { Manifest } from '@rasm/web-extension/manifest';
import { readManifest } from '@rasm/web-extension/manifest.node';
import { WebStore } from '@rasm/web-extension/web-store';
import { Cause, Effect, Option, Pull, Schema, SemVer, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeReleased = Schema.decodeUnknownOption(Schema.Struct({ file: Schema.NonEmptyString }));
const isVersionCore = Schema.is(Manifest.fields.version);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const ChromeVersionActions: versionActions['Class'] = versionActions({ manifests: [Manifest.file], options: WebStore.Names, decode: ({ text, file }) => NxWorkspace.decode(Manifest.Json, file)(text) })({
    readVersion: ({ manifest }) => Effect.succeed(manifest.display),
    writeVersion: Effect.fnUntraced(function* ({ text, file, manifest }, next) {
        const semver = yield* Effect.fromResult(SemVer.parse(next)).pipe(
            Effect.filterOrFail((parsed) => !SemVer.hasBuild(parsed) && isVersionCore(`${parsed.major}.${parsed.minor}.${parsed.patch}`)),
            Effect.mapError(() => new Cause.IllegalArgumentError(`${file} takes a SemVer version with no build metadata and a Chrome version core, not ${next}`)),
        );
        const stable = `${semver.major}.${semver.minor}.${semver.patch}`;
        const [major = 0, minor = 0, patch = 0, build = 0] = manifest.version.split('.').map(Number);
        const version = SemVer.isPrerelease(semver) || (build > 0 && Manifest.order(stable, manifest.version) <= 0) ? `${major}.${minor}.${patch}.${build + 1}` : stable;
        return NxWorkspace.editJson(text, [
            [['version'], version],
            [['version_name'], version === next ? undefined : next],
        ]);
    }),
    readRegistry: Effect.fnUntraced(
        function* ({ tree, root, options, read }, metadata) {
            const storePath = joinPathFragments(root, Listing.file);
            const listing = yield* Effect.fromOption(Option.fromNullishOr(tree.read(storePath, 'utf-8')), () => Cause.Done(`${storePath} does not exist`)).pipe(Effect.flatMap(NxWorkspace.decode(Listing.Json, storePath, Listing.decoding)));
            const item = yield* Effect.fromOption(Option.fromNullishOr(listing.item), () => Cause.Done(`${storePath} states no item`));
            const store = yield* Effect.flatMap(
                WebStore.connect(options),
                Effect.fromOption(() => Cause.Done(`${options.credential} or ${options.publisher} not set`)),
            );
            const local = yield* Option.match(decodeReleased(metadata), { onSome: ({ file }) => Effect.asSome(readManifest(resolve(tree.root, file))), onNone: () => read().pipe(Effect.map(Struct.get('manifest')), Effect.option) });
            const status = yield* store.status(item);
            return {
                currentVersion: local.pipe(
                    Option.filter(({ version }) => status.live.includes(version)),
                    Option.match({ onNone: () => status.latest, onSome: ({ display }) => display }),
                ),
                logText: `${WebStore.dashboard}: ${status.summary}`,
            };
        },
        Pull.catchDone((logText: string) => Effect.succeed({ currentVersion: null, logText })),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default ChromeVersionActions;
