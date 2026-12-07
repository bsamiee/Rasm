import { resolve } from 'node:path';
import { joinPathFragments } from '@nx/devkit';
import { versionActions } from '@rasm/nx/version-actions';
import { Cause, Config, Effect, Option, Predicate, Schema, SemVer, String } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { Chrome } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    credential: Schema.optionalKey(Schema.NonEmptyString),
    publisher: Schema.optionalKey(Schema.NonEmptyString),
});

// --- [ERRORS] --------------------------------------------------------------------------

class RegistryUnavailable extends Schema.TaggedError<RegistryUnavailable, { readonly brand: unique symbol }>()('RegistryUnavailable', {
    logText: Schema.String,
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const writeManifestVersion = Effect.fnUntraced(function* (text: string, next: string, file: string) {
    const current = yield* Chrome.decodeManifest(text, file);
    const parsed = yield* Effect.fromResult(SemVer.parse(next)).pipe(
        Effect.filterOrFail((semver) => !SemVer.hasBuild(semver)),
        Effect.filterOrFail(({ major, minor, patch }) => major <= Chrome.MAX_CHROME_PART && minor <= Chrome.MAX_CHROME_PART && patch <= Chrome.MAX_CHROME_PART),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} takes a SemVer version with parts <= ${Chrome.MAX_CHROME_PART} and no build metadata, not ${next}`)),
    );
    const currentParts = yield* Effect.fromOption(Chrome.parseChromeParts(current.version), () => new Cause.UnknownError(current.version, `${file} states invalid Chrome integer version ${current.version}`));
    const [c0, c1, c2, c3] = currentParts;
    const targetStable: readonly [number, number, number, number] = [parsed.major, parsed.minor, parsed.patch, 0];
    const bumpFourth = () => (c3 + 1 <= Chrome.MAX_CHROME_PART ? Effect.succeed(`${c0}.${c1}.${c2}.${c3 + 1}`) : Effect.fail(new Cause.UnknownError(current.version, `${file} cannot increment Chrome version part past ${Chrome.MAX_CHROME_PART}`)));
    const targetVersion = SemVer.isPrerelease(parsed) || (c3 > 0 && Chrome.ORDER_PARTS(targetStable, currentParts) <= 0) ? yield* bumpFourth() : `${parsed.major}.${parsed.minor}.${parsed.patch}`;
    const targetVersionName = targetVersion === next ? undefined : next;
    const formattingOptions = versionActions.detectJsonFormatting(text);
    const withVersion = applyEdits(text, modify(text, ['version'], targetVersion, { formattingOptions }));
    const written = targetVersionName !== undefined || current.version_name !== undefined ? applyEdits(withVersion, modify(withVersion, ['version_name'], targetVersionName, { formattingOptions })) : withVersion;
    const actual = Chrome.readDisplayVersion(yield* Chrome.decodeManifest(written, `${file} after writing ${next}`));
    return actual === next ? written : yield* new Cause.UnknownError(actual, `${file} states version ${actual} once ${next} is written`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ChromeVersionActions = versionActions({
    manifests: [Chrome.MANIFEST_FILE],
    options: Options,
    readVersion: (text, file) => Chrome.decodeManifest(text, file).pipe(Effect.map(Chrome.readDisplayVersion)),
    writeVersion: writeManifestVersion,
    readRegistry: Effect.fnUntraced(function* ({ tree, root, options: { credential = Chrome.DEFAULT_CREDENTIAL, publisher = Chrome.DEFAULT_PUBLISHER }, manifestPath }, metadata) {
        const storePath = joinPathFragments(root, Chrome.STORE_FILE);
        return yield* Effect.gen(function* () {
            const storeText = yield* Effect.fromNullishOr(tree.read(storePath, 'utf-8')).pipe(Effect.mapError(() => RegistryUnavailable.make({ logText: `${storePath} does not exist` })));
            const { item } = yield* Chrome.decodeStore(storeText, storePath);
            const itemId = yield* Effect.fromNullishOr(item).pipe(Effect.mapError(() => RegistryUnavailable.make({ logText: `${storePath} states no item` })));
            const [token, publisherId] = yield* Effect.all([Config.option(Config.NonEmptyString(credential)), Config.option(Config.NonEmptyString(publisher))]).pipe(
                Effect.map(Option.all),
                Effect.flatMap(Effect.fromOption),
                Effect.mapError(() => RegistryUnavailable.make({ logText: `${credential} or ${publisher} not set` })),
            );
            const archiveOption = metadata['file'];
            const manifestFile = manifestPath(Chrome.MANIFEST_FILE);
            const localManifest =
                Predicate.isString(archiveOption) && String.isNonEmpty(archiveOption)
                    ? Option.some(yield* Chrome.readArchiveManifest(resolve(tree.root, archiveOption)))
                    : yield* versionActions.readText(tree, manifestFile).pipe(
                          Effect.flatMap((text) => Chrome.decodeManifest(text, manifestFile)),
                          Effect.option,
                      );
            const status = yield* Chrome.fetchStoreStatus(publisherId, itemId, token).pipe(Effect.provide(FetchHttpClient.layer));
            const { liveVersions, latestVersion, state } = Chrome.summarizeStatus(status);
            const currentVersion = localManifest.pipe(
                Option.filter(({ version }) => liveVersions.includes(version)),
                Option.match({ onNone: () => latestVersion, onSome: Chrome.readDisplayVersion }),
            );
            return { currentVersion, logText: `${Chrome.DASHBOARD}: ${state}` };
        }).pipe(Effect.catchTag('RegistryUnavailable', ({ logText }) => Effect.succeed({ currentVersion: null, logText })));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default ChromeVersionActions;
