import { extname } from 'node:path';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, Formatter, Function, Match, Option, Predicate, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION_KEY = 'CFBundleShortVersionString';
const LINE_BREAK = /\r\n|\r|\n/gv;
const CLOSE_STRING = /<\/string[\t\n\r ]*>/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ manifest: Schema.optionalKey(Schema.NonEmptyString), feed: Schema.optionalKey(Schema.NonEmptyString) });

const decodeFeedMetadata = Schema.decodeUnknownOption(Schema.Struct({ feed: Schema.NonEmptyString }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const describeCause = (cause: unknown): string => (Error.isError(cause) ? cause.message : Formatter.format(cause));

const scanXmlPlist = Effect.fnUntraced(function* (text: string) {
    const events = yield* Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString({ positions: true })), Stream.runCollect);
    const initial = {
        stack: Array.empty<string>(),
        hasDict: false,
        dictIndex: 0,
        keyBuf: Option.none<string>(),
        lastKey: Option.none<string>(),
        capture: Option.none<{ readonly start: Xml.StartElement; readonly text: string }>(),
        matches: Array.empty<{ readonly start: Xml.StartElement; readonly text: string; readonly isString: boolean }>(),
    };
    const { hasDict, matches } = Array.reduce(events, initial, (state, event) => {
        const atRootDict = state.stack.length === 2 && state.stack[0] === 'plist' && state.stack[1] === 'dict';
        const inDictChild = state.stack.length === 3 && state.stack[0] === 'plist' && state.stack[1] === 'dict';
        return Match.value(event).pipe(
            Match.tag('StartElement', (start) => ({
                ...state,
                stack: [...state.stack, start.name],
                hasDict: state.hasDict || (state.stack.length === 1 && state.stack[0] === 'plist' && start.name === 'dict'),
                dictIndex: atRootDict ? state.dictIndex + 1 : state.dictIndex,
                keyBuf: atRootDict && state.dictIndex % 2 === 0 && start.name === 'key' ? Option.some('') : state.keyBuf,
                capture: atRootDict && state.dictIndex % 2 === 1 && Option.contains(state.lastKey, VERSION_KEY) ? Option.some({ start, text: '' }) : state.capture,
            })),
            Match.tag('Text', ({ text: chunk }) => ({ ...state, keyBuf: inDictChild ? Option.map(state.keyBuf, (held) => `${held}${chunk}`) : state.keyBuf, capture: inDictChild ? Option.map(state.capture, (held) => ({ ...held, text: `${held.text}${chunk}` })) : state.capture })),
            Match.tag('EndElement', () =>
                inDictChild
                    ? {
                          ...state,
                          stack: state.stack.slice(0, -1),
                          lastKey: Option.match(state.keyBuf, { onSome: (key) => Option.some(key.trim()), onNone: () => Option.match(state.capture, { onSome: Option.none, onNone: () => state.lastKey }) }),
                          keyBuf: Option.none(),
                          capture: Option.none(),
                          matches: Option.match(state.capture, { onNone: () => state.matches, onSome: ({ start, text: captured }) => [...state.matches, { start, text: captured, isString: start.name === 'string' }] }),
                      }
                    : { ...state, stack: state.stack.slice(0, -1) },
            ),
            Match.orElse(() => state),
        );
    });
    return yield* Match.value({ hasDict, matches }).pipe(
        Match.when({ hasDict: false }, () => Effect.fail(new Cause.UnknownError(VERSION_KEY, 'missing plist dict'))),
        Match.when({ matches: (rows) => rows.length === 0 }, () => Effect.fail(new Cause.UnknownError(VERSION_KEY, `no ${VERSION_KEY}`))),
        Match.when({ matches: (rows) => rows.length > 1 }, () => Effect.fail(new Cause.UnknownError(VERSION_KEY, `duplicate ${VERSION_KEY}`))),
        Match.orElse(({ matches: [found] }) => (found?.isString === true ? Effect.succeed(found) : Effect.fail(new Cause.UnknownError(VERSION_KEY, `${VERSION_KEY} is not a string`)))),
    );
});

const xmlPlistVersion = Effect.fnUntraced(function* (text: string, version?: string) {
    const found = yield* scanXmlPlist(text);
    return yield* version === undefined
        ? Effect.succeed(found.text)
        : Effect.gen(function* () {
              const offset = Option.all([Option.fromUndefinedOr(found.start.line), Option.fromUndefinedOr(found.start.column)]).pipe(
                  Option.flatMap(([line, column]) => (line === 1 ? Option.some(0) : Array.get(text.matchAll(LINE_BREAK).toArray(), line - 2).pipe(Option.map((entry) => entry.index + entry[0].length))).pipe(Option.map((start) => start + column - 1))),
              );
              const span = Option.flatMap(offset, (start) =>
                  Option.liftPredicate(text.indexOf('>', start), (index) => index >= 0).pipe(
                      Option.flatMap((closeOpen) => (text[closeOpen - 1] === '/' ? Option.some({ start, end: closeOpen + 1 }) : Option.fromNullOr(CLOSE_STRING.exec(text.slice(closeOpen + 1))).pipe(Option.map((match) => ({ start, end: closeOpen + 1 + match.index + match[0].length }))))),
                  ),
              );
              const { start, end } = yield* Effect.fromOption(span).pipe(Effect.mapError(() => new Cause.UnknownError(VERSION_KEY, `cannot locate ${VERSION_KEY} element`)));
              const replacement = yield* Stream.fromIterable(Xml.toEvents({ name: 'string', attributes: found.start.attributes, children: [version] })).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString);
              return `${text.slice(0, start)}${replacement}${text.slice(end)}`;
          });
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
    writeVersion: ({ text, file }, version) => (extname(file) === '.plist' ? plistVersion(text, version) : XcodeProject.writeVersion(text, version)).pipe(Effect.mapError((cause: unknown) => new Cause.UnknownError(cause, `Cannot update ${file}: ${describeCause(cause)}`))),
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
