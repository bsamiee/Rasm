import { resolve } from 'node:path';
import { joinPathFragments } from '@nx/devkit';
import { versionActions } from '@rasm/nx/version-actions';
import detectIndent from 'detect-indent';
import { detectNewlineGraceful } from 'detect-newline';
import { Cause, Effect, Option, Predicate, Pull, Record, Schema, SemVer, String } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { ChromeError } from '#/errors';
import { Listing } from '#/listing';
import { Manifest } from '#/manifest';
import { WebStore } from '#/web-store';

// --- [COMPOSITION] ---------------------------------------------------------------------

const ChromeVersionActions = versionActions({
    manifests: [Manifest.file],
    options: Schema.Struct({
        credential: Schema.optionalKey(Schema.NonEmptyString),
        publisher: Schema.optionalKey(Schema.NonEmptyString),
    }),
    readVersion: ({ text, file }) => Effect.map(Manifest.decode(text, file), (manifest) => manifest.display),
    writeVersion: Effect.fnUntraced(function* ({ text, file }, next) {
        const current = yield* Manifest.decode(text, file);
        const semver = yield* Effect.fromResult(SemVer.parse(next)).pipe(
            Effect.filterOrFail((parsed) => !SemVer.hasBuild(parsed) && Schema.is(Manifest.fields.version)(`${parsed.major}.${parsed.minor}.${parsed.patch}`)),
            Effect.mapError(() => new Cause.IllegalArgumentError(`${file} takes a SemVer version with no build metadata and a Chrome version core, not ${next}`)),
        );
        const stable = `${semver.major}.${semver.minor}.${semver.patch}`;
        const [major = 0, minor = 0, patch = 0, build = 0] = current.version.split('.').map(Number);
        const version = SemVer.isPrerelease(semver) || (build > 0 && Manifest.order(stable, current.version) <= 0) ? `${major}.${minor}.${patch}.${build + 1}` : stable;
        const { type, amount } = detectIndent(text);
        const written = Record.reduce({ version, version_name: version === next ? undefined : next }, text, (edited, value, key) => applyEdits(edited, modify(edited, [key], value, { formattingOptions: { insertSpaces: type !== 'tab', tabSize: amount, eol: detectNewlineGraceful(text) } })));
        return yield* Manifest.decode(written, `${file} writing ${next}`).pipe(
            Effect.filterOrFail(
                ({ display }) => display === next,
                ({ display }) => ChromeError.of({ _tag: 'Refused', answer: display }, `${file} writing ${next}`)(),
            ),
            Effect.as(written),
        );
    }),
    readRegistry: Effect.fnUntraced(
        function* ({ tree, root, options: { credential = WebStore.environment.credential, publisher = WebStore.environment.publisher }, manifestPath }, metadata) {
            const storePath = joinPathFragments(root, Listing.file);
            const listing = yield* Effect.fromOption(Option.fromNullishOr(tree.read(storePath, 'utf-8')), () => Cause.Done(`${storePath} does not exist`)).pipe(Effect.flatMap((text) => Listing.decode(text, storePath)));
            const item = yield* Effect.fromOption(Option.fromNullishOr(listing.item), () => Cause.Done(`${storePath} states no item`));
            const store = yield* Effect.flatMap(
                WebStore.connect({ credential, publisher }),
                Effect.fromOption(() => Cause.Done(`${credential} or ${publisher} not set`)),
            );
            const archive = metadata['file'];
            const manifestFile = manifestPath(Manifest.file);
            const local =
                Predicate.isString(archive) && String.isNonEmpty(archive)
                    ? Option.some(yield* Manifest.read(resolve(tree.root, archive)))
                    : yield* versionActions.readText(tree, manifestFile).pipe(
                          Effect.flatMap((text) => Manifest.decode(text, manifestFile)),
                          Effect.option,
                      );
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
