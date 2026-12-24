import { extname } from 'node:path';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, Formatter, Function, Option, Predicate, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION_KEY = 'CFBundleShortVersionString';
const LINE_BREAK = /\r\n|\r|\n/gv;
const STRING_ELEMENT = /^<string\b[^>]*(?:\/>|>[^<]*<\/string\s*>)/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString), feed: Schema.optionalKey(Schema.NonEmptyString) });

const decodeFeedMetadata = Schema.decodeUnknownOption(Schema.Struct({ feed: Schema.NonEmptyString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const describeCause = (cause: unknown): string => (Error.isError(cause) ? cause.message : Formatter.format(cause));

const xmlPlistVersion = Effect.fnUntraced(function* (text: string, version?: string) {
    const [found, ...others] = yield* XcodeProject.plistValues(text, VERSION_KEY);
    const { text: stated, line = 1, column = 1 } = yield* found?.name === 'string' && others.length === 0 ? Effect.succeed(found) : Effect.fail(new Cause.UnknownError(VERSION_KEY, `states no single ${VERSION_KEY} string`));
    const start = ([0, ...text.matchAll(LINE_BREAK).map(({ index, 0: match }) => index + match.length)][line - 1] ?? 0) + column - 1;
    return version === undefined ? stated : `${text.slice(0, start)}${text.slice(start).replace(STRING_ELEMENT, `<string>${version}</string>`)}`;
});

const plistVersion = (text: string, version?: string) =>
    text.startsWith('bplist00') ? Effect.map(run(['plutil', ...(version === undefined ? Array.make('-extract', VERSION_KEY, 'raw') : Array.make('-replace', VERSION_KEY, '-string', version)), '-o', '-', '-'], { stdin: Stream.encodeText(Stream.make(text)) }), Struct.get('stdout')) : xmlPlistVersion(text, version);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const SwiftVersionActions = versionActions({
    options: Options,
    manifests: (_, { manifest }) => Array.fromNullishOr(manifest),
    decode: ({ text, file }) => {
        const fail = (cause: unknown) => new Cause.UnknownError(cause, `Cannot read the version of ${file}: ${describeCause(cause)}`);
        return extname(file) === '.plist' ? plistVersion(text).pipe(Effect.mapBoth({ onSuccess: String.trim, onFailure: fail })) : XcodeProject.readVersion(text).pipe(Effect.mapError(fail));
    },
})({
    readVersion: ({ manifest }) => Effect.succeed(manifest),
    writeVersion: ({ text, file }, version) => (extname(file) === '.plist' ? plistVersion(text, version).pipe(Effect.mapError((cause: unknown) => new Cause.UnknownError(cause, `Cannot update ${file}: ${describeCause(cause)}`))) : Effect.succeed(XcodeProject.writeVersion(text, version))),
    readRegistry: ({ options }, metadata) =>
        Option.match(
            decodeFeedMetadata(metadata).pipe(
                Option.map(Struct.get('feed')),
                Option.orElse(() => Option.fromUndefinedOr(options.feed)),
            ),
            {
                onNone: () => Effect.succeed(null),
                onSome: Effect.fnUntraced(function* (url) {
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
                    const items = yield* Option.match(body, { onNone: () => Effect.succeed(Array.empty<Xml.Element>()), onSome: (xml) => Stream.make(xml).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['rss', 'channel', 'item'])), Stream.runCollect) });
                    const versions = items.flatMap((item) => {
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
                    return (
                        Release.latestSemver(versions, `Sparkle appcast at ${url}`) ??
                        Array.head(versions).pipe(
                            Option.map((currentVersion) => ({ currentVersion, logText: `Sparkle appcast at ${url}` })),
                            Option.getOrNull,
                        )
                    );
                }),
            },
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default SwiftVersionActions;
