import { extname } from 'node:path';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Cause, Effect, Formatter, Function, Option, Schema, String, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION_KEY = 'CFBundleShortVersionString';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString), feed: Schema.optionalKey(Schema.NonEmptyString) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const plistVersion = Effect.fnUntraced(function* (text: string, version?: string) {
    const [found, ...others] = yield* XcodeProject.plistValues(text, VERSION_KEY);
    const { text: stated, start, end } = yield* found?.name === 'string' && others.length === 0 ? Effect.succeed(found) : Effect.fail(new Cause.UnknownError(VERSION_KEY, `states no single ${VERSION_KEY} string`));
    return version === undefined ? stated : `${text.slice(0, start)}<string>${version}</string>${text.slice(end)}`;
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const SwiftVersionActions = versionActions({
    options: Options,
    manifests: (_, { manifest }) => Array.fromNullishOr(manifest),
    decode: ({ text, file }) => {
        const fail = (cause: unknown) => new Cause.UnknownError(cause, `Cannot read the version of ${file}: ${Error.isError(cause) ? cause.message : Formatter.format(cause)}`);
        return extname(file) === '.plist' ? plistVersion(text).pipe(Effect.mapBoth({ onSuccess: String.trim, onFailure: fail })) : XcodeProject.readVersion(text).pipe(Effect.mapError(fail));
    },
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest),
    writeVersion: ({ text, file }, version) => (extname(file) === '.plist' ? plistVersion(text, version) : Effect.succeed(XcodeProject.writeVersion(text, version))),
    readRegistry: ({ options: { feed } }) =>
        UndefinedOr.match(feed, {
            onUndefined: () => Effect.succeed(null),
            onDefined: Effect.fnUntraced(function* (url) {
                const body = yield* HttpClient.get(url).pipe(
                    Effect.flatMap(
                        HttpClientResponse.matchStatus({
                            404: () => Effect.succeedNone,
                            orElse: Function.flow(
                                HttpClientResponse.filterStatusOk,
                                Effect.flatMap((response) => response.text),
                                Effect.asSome,
                            ),
                        }),
                    ),
                );
                const feedRoot = yield* body.pipe(
                    Option.map((xml) => Effect.fromResult(Xml.parse(xml))),
                    Effect.transposeOption,
                );
                const versions = Option.toArray(feedRoot)
                    .flatMap(Xml.children('channel'))
                    .flatMap(Xml.children('item'))
                    .flatMap((item) => {
                        const enclosure = Xml.child(item, 'enclosure');
                        const stated = ['shortVersionString', 'version'].flatMap((key) => [
                            Xml.child(item, `sparkle:${key}`).pipe(
                                Option.orElse(() => Xml.child(item, key)),
                                Option.map(Xml.text),
                            ),
                            Option.flatMapNullishOr(enclosure, ({ attributes }) => attributes[`sparkle:${key}`]),
                        ]);
                        return Option.toArray(Array.findFirst(Array.getSomes(stated).map(String.trim), String.isNonEmpty));
                    });
                return (
                    Release.latestSemver(versions, `Sparkle appcast at ${url}`) ??
                    Array.head(versions).pipe(
                        Option.map((currentVersion) => ({ currentVersion, logText: `Sparkle appcast at ${url}` })),
                        Option.getOrNull,
                    )
                );
            }),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default SwiftVersionActions;
