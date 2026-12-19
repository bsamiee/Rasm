import { extname } from 'node:path';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, Formatter, Function, Option, Predicate, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { XcodeProject } from '#/xcode-project';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString), feed: Schema.optionalKey(Schema.NonEmptyString) });

const decodeFeedMetadata = Schema.decodeUnknownOption(Schema.Struct({ feed: Schema.NonEmptyString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const describeCause = (cause: unknown): string => (Error.isError(cause) ? cause.message : Formatter.format(cause));
const plistVersion = (text: string, version?: string) => {
    const [verb, ...flags] = version === undefined ? Array.make('-extract', 'raw') : Array.make('-replace', '-string', version);
    return Effect.map(run(['plutil', verb, 'CFBundleShortVersionString', ...flags, '-o', '-', '-'], { stdin: Stream.encodeText(Stream.make(text)) }), Struct.get('stdout'));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SwiftVersionActions = versionActions({
    options: Options,
    manifests: (_, { manifest }) => Array.fromNullishOr(manifest),
    decode: ({ text, file }) => {
        const fail = (cause: unknown) => new Cause.UnknownError(cause, `Cannot read the version of ${file}: ${describeCause(cause)}`);
        return extname(file) === '.plist' ? plistVersion(text).pipe(Effect.mapBoth({ onSuccess: String.trim, onFailure: fail })) : XcodeProject.readVersion(text).pipe(Effect.mapError(fail));
    },
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest),
    writeVersion: ({ text, file }, version) => (extname(file) === '.plist' ? plistVersion(text, version) : XcodeProject.writeVersion(text, version)).pipe(Effect.mapError((cause: unknown) => new Cause.UnknownError(cause, `Cannot update ${file}: ${describeCause(cause)}`))),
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
            const enclosure = children.find(({ name }) => name === 'enclosure')?.attributes;
            return Option.toArray(
                Array.findFirst(['shortVersionString', 'version'], (key) => {
                    const qualified = `sparkle:${key}`;
                    const element = children.find(({ name }) => name === key || name === qualified);
                    return Array.findFirst([element?.children.filter(Predicate.isString).join(''), enclosure?.[qualified]], (text) => Option.fromUndefinedOr(text).pipe(Option.map(String.trim), Option.filter(String.isNonEmpty)));
                }),
            );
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
