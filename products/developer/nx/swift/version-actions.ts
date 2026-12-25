import { extname } from 'node:path';
import { versionActions } from '@rasm/nx/release/version-actions';
import { Array, Cause, Effect, Function, Option, Result, Schema, SemVer, String, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION_KEY = 'CFBundleShortVersionString';
const SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString), feed: Schema.optionalKey(Schema.NonEmptyString) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const writePlistVersion = Effect.fnUntraced(function* (text: string, version?: string) {
    const [value, ...others] = yield* XcodeProject.plistValues(text, VERSION_KEY);
    const { text: currentVersion, start, end } = yield* value?.name === 'string' && others.length === 0 ? Effect.succeed(value) : Effect.fail(new Cause.UnknownError(VERSION_KEY, `states no single ${VERSION_KEY} string`));
    return version === undefined ? currentVersion : `${text.slice(0, start)}<string>${version}</string>${text.slice(end)}`;
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const SwiftVersionActions = versionActions({ options: Options, manifests: ({ manifest }) => Array.fromNullishOr(manifest), manifest: ({ text, file }) => (extname(file) === '.plist' ? Effect.map(writePlistVersion(text), String.trim) : XcodeProject.readVersion(text)) })({
    readVersion: ({ manifest }) => manifest,
    writeVersion: ({ text, file }, version) => (extname(file) === '.plist' ? writePlistVersion(text, version) : XcodeProject.writeVersion(text, version)),
    readRegistry: ({ options: { feed } }) =>
        UndefinedOr.match(feed, {
            onUndefined: () => null,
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
                    Option.map((xml) => Effect.fromResult(Xml.parse(xml, { namespaces: 'strict' }))),
                    Effect.transposeOption,
                );
                const versions = Option.toArray(feedRoot)
                    .flatMap(Xml.children('channel'))
                    .flatMap(Xml.children('item'))
                    .flatMap((item) => {
                        const enclosure = Xml.child(item, 'enclosure');
                        const candidates = ['shortVersionString', 'version'].flatMap((name) => [Option.map(Xml.child(item, `{${SPARKLE}}${name}`), Xml.text), Option.flatMap(enclosure, (element) => Xml.attribute(element, SPARKLE, name))]);
                        return Option.toArray(Array.findFirst(Array.getSomes(candidates).map(String.trim), String.isNonEmpty));
                    });
                const logText = `Sparkle appcast at ${url}`;
                return versions.some(Function.flow(SemVer.parse, Result.isSuccess)) ? { versions, logText } : { currentVersion: versions[0] ?? null, logText };
            }),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default SwiftVersionActions;
