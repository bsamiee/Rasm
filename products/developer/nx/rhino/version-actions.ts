import { basename } from 'node:path';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Cause, Effect, flow, Match, Option, Predicate, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const START_TAG = /^<(?:[^>"']|"[^"]*"|'[^']*')*>/u;
const VERSION_BODY = /^(?:<!--[\s\S]*?-->|[^<])*?(?=<\/Version\s*>)/u;

// --- [MODELS] --------------------------------------------------------------------------

class ManifestOptions extends Schema.Opaque<ManifestOptions>()(
    Schema.Struct({
        manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        ...Struct.Record(['name', 'source'], Schema.optionalKey(Schema.NonEmptyString)),
    }),
) {}

const YakVersions = Schema.Array(
    Schema.Struct({
        version: Schema.String,
        distributions: Schema.Array(Schema.Struct({ filename: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const RhinoVersionActions: versionActions['Class'] = versionActions({
    options: ManifestOptions,
    manifests: (_, { manifests }) => manifests,
    decode: Effect.fnUntraced(function* ({ text, file }) {
        return yield* Stream.make(text).pipe(
            Stream.pipeThroughChannel(Xml.decodeString({ positions: true })),
            Stream.runFold(
                () => ({ stack: Array.empty<string>(), open: Option.none<readonly [Xml.StartElement, string]>(), found: Option.none<readonly [Xml.StartElement, string]>() }),
                (state, event) =>
                    Match.value(event).pipe(
                        Match.tag('StartElement', (start) => ({
                            ...state,
                            stack: [...state.stack, start.name],
                            open: state.stack.length === 2 && state.stack[1] === 'PropertyGroup' && start.name === 'Version' ? Option.some([start, ''] as const) : state.open,
                        })),
                        Match.tag('Text', (chunk) => ({ ...state, open: Option.map(state.open, ([start, value]) => [start, `${value}${chunk.text}`] as const) })),
                        Match.tag('EndElement', () => ({
                            stack: state.stack.slice(0, -1),
                            open: state.stack.length === 3 ? Option.none() : state.open,
                            found: Option.filter(state.open, ([, value]) => state.stack.length === 3 && String.isNonEmpty(value.trim())).pipe(Option.orElse(() => state.found)),
                        })),
                        Match.orElse(() => state),
                    ),
            ),
            Effect.flatMap(({ found }) =>
                found.pipe(
                    Effect.fromOption,
                    Effect.mapError(() => new Cause.NoSuchElementError(`${file}: no Version property in a PropertyGroup`)),
                ),
            ),
            Effect.flatMap(([{ line = 0, column = 0 }, value]) =>
                Option.fromNullishOr([Number(text.startsWith('\uFEFF')), ...Array.fromIterable(text.matchAll(/\r\n|\r|\n/gu)).map((match) => match.index + match[0].length)][line - 1]).pipe(
                    Option.map((lineStart) => lineStart + column - 1),
                    Option.flatMap((tag) => Option.fromNullishOr(START_TAG.exec(text.slice(tag))?.[0]).pipe(Option.map((opening) => tag + opening.length))),
                    Option.flatMap((body) => Option.fromNullishOr(VERSION_BODY.exec(text.slice(body))?.[0]).pipe(Option.map((inner) => [text.slice(0, body), value.trim(), text.slice(body + inner.length)] as const))),
                    Effect.fromOption,
                    Effect.mapError(() => new Cause.NoSuchElementError(`${file}: no closing Version tag in PropertyGroup`)),
                ),
            ),
        );
    }),
})({
    readVersion: ({ manifest: [, version] }) => Effect.succeed(version),
    readRegistry: ({ actions, options: { name, source } }, { file }) => {
        const archive = Option.liftPredicate(file, Predicate.isString).pipe(Option.filter(String.isNonEmpty));
        const url = `${(source ?? 'https://yak.rhino3d.com').replace(/(?<!\/)\/+$/u, '')}/versions/${encodeURIComponent(name ?? actions.projectGraphNode.name)}`;
        return HttpClient.get(url).pipe(
            Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed([]), orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(HttpClientResponse.schemaBodyJson(YakVersions))) })),
            Effect.map((listed) =>
                archive.pipe(
                    Option.map((path) => basename(path.replaceAll('\\', '/'))),
                    Option.match({
                        onNone: () => Release.latestSemver(Array.map(listed, Struct.get('version')), url),
                        onSome: (filename) =>
                            Array.findFirst(listed, ({ distributions }) => distributions.some((dist) => dist.filename.toLowerCase() === filename.toLowerCase())).pipe(
                                Option.map(({ version }) => ({ currentVersion: version, logText: `${url} (${filename})` })),
                                Option.getOrNull,
                            ),
                    }),
                ),
            ),
        );
    },
    writeVersion: ({ manifest: [before, , after] }, version) => Effect.succeed(`${before}${version}${after}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default RhinoVersionActions;
