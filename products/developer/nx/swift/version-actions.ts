import { extname } from 'node:path';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, Formatter, Function, Option, Predicate, Schema, SemVer, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { analyzer } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHORT_VERSION = 'CFBundleShortVersionString';
const VERSION_ELEMENTS = new Set(['sparkle:shortVersionString', 'shortVersionString']);
const BUILD_ELEMENTS = new Set(['sparkle:version', 'version']);

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    manifest: Schema.optionalKey(Schema.NonEmptyString),
    feed: Schema.optionalKey(Schema.NonEmptyString),
});

const FeedMetadata = Schema.Struct({ feed: Schema.NonEmptyString });
const ProjectVersion = Schema.fromJsonString(Schema.Struct({ version: Schema.optionalKey(Schema.String), project: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const describeCause = (cause: unknown): string => (Error.isError(cause) ? cause.message : Formatter.format(cause));

const runWithInput = (argv: Array.NonEmptyReadonlyArray<string>, input: string) => Effect.map(run(argv, { stdin: Stream.encodeText(Stream.make(input)) }), Struct.get('stdout'));

const invokeVersion = (text: string, args: readonly string[]) => Effect.flatMap(analyzer(), (core) => runWithInput([core, 'version', ...args], text)).pipe(Effect.flatMap(Schema.decodeEffect(ProjectVersion)));

const extractItemVersion = (item: Xml.Element): Option.Option<string> => {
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
    return Array.head(Array.getSomes([fromElement(VERSION_ELEMENTS), fromEnclosure('sparkle:shortVersionString'), fromElement(BUILD_ELEMENTS), fromEnclosure('sparkle:version')]));
};

const newestAppcastVersion = (xml: string) =>
    Stream.make(xml).pipe(
        Stream.pipeThroughChannel(Xml.decodeString()),
        Stream.pipeThroughChannel(Xml.elements(['rss', 'channel', 'item'])),
        Stream.runCollect,
        Effect.map((items) => {
            const versions = Array.getSomes(items.map(extractItemVersion));
            const parsed = Array.getSomes(versions.map((raw) => Option.getSuccess(SemVer.parse(raw))));
            return Array.isReadonlyArrayNonEmpty(parsed) ? Array.max(parsed, SemVer.Order).pipe(SemVer.format, Option.some) : Array.head(versions);
        }),
    );

const readAppcastVersion = Effect.fnUntraced(function* (url: string) {
    const xml = yield* HttpClient.get(url).pipe(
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
        Effect.provide(FetchHttpClient.layer),
    );
    return yield* Option.match(xml, {
        onNone: () => Effect.succeed(null),
        onSome: (body) =>
            Effect.map(
                newestAppcastVersion(body),
                Option.match({
                    onNone: () => null,
                    onSome: (currentVersion) => ({ currentVersion, logText: `Sparkle appcast at ${url}` }),
                }),
            ),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SwiftVersionActions = versionActions({
    options: Options,
    manifests: (_, { manifest }) => Array.fromNullishOr(manifest),
    readSource: Effect.fnUntraced(function* ({ tree, manifestPath }) {
        const rawPath = manifestPath();
        const file = yield* String.isNonEmpty(rawPath) ? Effect.succeed(rawPath) : Effect.fail(new Cause.NoSuchElementError('No manifest configured'));
        const text = yield* versionActions.readText(tree, file).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Cannot read the version of ${file}: file not found`)));
        const read =
            extname(file) === '.plist'
                ? Effect.map(runWithInput(['plutil', '-extract', SHORT_VERSION, 'raw', '-o', '-', '-'], text), String.trim)
                : invokeVersion(text, []).pipe(
                      Effect.flatMap(({ version }) => Effect.fromNullishOr(version)),
                      Effect.mapError((cause) => (Cause.isNoSuchElementError(cause) ? new Cause.UnknownError(cause, 'no MARKETING_VERSION') : cause)),
                  );
        const currentVersion = yield* Effect.mapError(read, (cause) => new Cause.UnknownError(cause, `Cannot read the version of ${file}: ${describeCause(cause)}`));
        return { currentVersion, manifestPath: file };
    }),
    readRegistry: Effect.fnUntraced(function* ({ options }, metadata) {
        const feed = Schema.decodeUnknownOption(FeedMetadata)(metadata).pipe(
            Option.map(Struct.get('feed')),
            Option.orElse(() => Option.fromUndefinedOr(options.feed)),
        );
        return yield* Option.match(feed, {
            onNone: () => Effect.succeed(null),
            onSome: readAppcastVersion,
        });
    }),
    updateVersion: Effect.fnUntraced(function* ({ tree, manifestsToUpdate }, newVersion) {
        const edits = yield* Effect.forEach(
            manifestsToUpdate,
            Effect.fnUntraced(function* (file) {
                const text = yield* versionActions.readText(tree, file).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Cannot update ${file}: file not found`)));
                const updated = yield* (extname(file) === '.plist' ? runWithInput(['plutil', '-replace', SHORT_VERSION, '-string', newVersion, '-o', '-', '-'], text) : Effect.map(invokeVersion(text, ['--marketing-version', newVersion]), Struct.get('project'))).pipe(
                    Effect.mapError((cause) => new Cause.UnknownError(cause, `Cannot update ${file}: ${describeCause(cause)}`)),
                );
                return { file, text, updated };
            }),
            { concurrency: 'unbounded' },
        );
        return edits.map(({ file, text, updated }) => {
            (updated === text ? Function.constVoid : () => tree.write(file, updated))();
            return `Updated ${file}`;
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default SwiftVersionActions;
