import { extname } from 'node:path';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, Formatter, Function, Option, Predicate, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { XcodeProject } from '#/xcode-project';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHORT_VERSION = 'CFBundleShortVersionString';
const VERSION_ELEMENTS = new Set(['sparkle:shortVersionString', 'shortVersionString']);
const BUILD_ELEMENTS = new Set(['sparkle:version', 'version']);

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    manifest: Schema.optionalKey(Schema.NonEmptyString),
    feed: Schema.optionalKey(Schema.NonEmptyString),
});

const decodeFeedMetadata = Schema.decodeUnknownOption(Schema.Struct({ feed: Schema.NonEmptyString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const describeCause = (cause: unknown): string => (Error.isError(cause) ? cause.message : Formatter.format(cause));
const runWithInput = (argv: Array.NonEmptyReadonlyArray<string>, input: string) => Effect.map(run(argv, { stdin: Stream.encodeText(Stream.make(input)) }), Struct.get('stdout'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const SwiftVersionActions = versionActions({
    options: Options,
    manifests: (_, { manifest }) => Array.fromNullishOr(manifest),
    decode: ({ text, file }) => {
        const fail = (cause: unknown) => new Cause.UnknownError(cause, `Cannot read the version of ${file}: ${describeCause(cause)}`);
        return extname(file) === '.plist' ? runWithInput(['plutil', '-extract', SHORT_VERSION, 'raw', '-o', '-', '-'], text).pipe(Effect.mapBoth({ onSuccess: String.trim, onFailure: fail })) : XcodeProject.readVersion(text).pipe(Effect.mapError(fail));
    },
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest),
    writeVersion: ({ text, file }, version) => {
        const fail = (cause: unknown) => new Cause.UnknownError(cause, `Cannot update ${file}: ${describeCause(cause)}`);
        return extname(file) === '.plist' ? runWithInput(['plutil', '-replace', SHORT_VERSION, '-string', version, '-o', '-', '-'], text).pipe(Effect.mapError(fail)) : XcodeProject.writeVersion(text, version).pipe(Effect.mapError(fail));
    },
    readRegistry: Effect.fnUntraced(function* ({ options }, metadata) {
        const feed = decodeFeedMetadata(metadata).pipe(
            Option.map(Struct.get('feed')),
            Option.orElse(() => Option.fromUndefinedOr(options.feed)),
        );
        const xml = yield* feed.pipe(
            Option.map((url) =>
                HttpClient.get(url).pipe(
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
                ),
            ),
            Effect.transposeOption,
        );
        const items = yield* xml.pipe(
            Option.flatten,
            Option.map((body) => Stream.make(body).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['rss', 'channel', 'item'])), Stream.runCollect)),
            Effect.transposeOption,
        );
        const versions = Option.getOrElse(items, Array.empty).flatMap((item) => {
            const children = item.children.filter((child): child is Xml.Element => !Predicate.isString(child));
            const fromElement = (names: ReadonlySet<string>) =>
                Array.findFirst(children, ({ name }) => names.has(name)).pipe(
                    Option.map((element) => element.children.filter(Predicate.isString).join('').trim()),
                    Option.filter(String.isNonEmpty),
                );
            const fromEnclosure = (attribute: string) =>
                Array.findFirst(children, ({ name }) => name === 'enclosure').pipe(
                    Option.flatMap(({ attributes }) => Option.fromUndefinedOr(attributes[attribute])),
                    Option.map(String.trim),
                    Option.filter(String.isNonEmpty),
                );
            return Array.take(Array.getSomes([fromElement(VERSION_ELEMENTS), fromEnclosure('sparkle:shortVersionString'), fromElement(BUILD_ELEMENTS), fromEnclosure('sparkle:version')]), 1);
        });
        return Option.match(feed, {
            onNone: () => null,
            onSome: (url) =>
                Release.latestSemver(versions, `Sparkle appcast at ${url}`) ??
                Array.head(versions).pipe(
                    Option.map((currentVersion) => ({ currentVersion, logText: `Sparkle appcast at ${url}` })),
                    Option.getOrNull,
                ),
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default SwiftVersionActions;
