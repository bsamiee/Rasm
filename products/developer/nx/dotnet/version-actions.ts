import { basename } from 'node:path';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, flow, Function, Match, Option, Predicate, Result, Schema, SemVer, Stream, String, Struct } from 'effect';
import { Xml, Yaml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const START_TAG = /^<(?:[^>"']|"[^"]*"|'[^']*')*>/u;
const VERSION_BODY = /^(?:<!--[\s\S]*?-->|[^<])*?(?=<\/Version\s*>)/u;
const YAK_QUOTED_VERSION = /^\uFEFF?version:[ \t]*(?<quote>['"])(?<value>[^\r\n]*?)\k<quote>[ \t]*(?:#[^\r\n]*)?(?=\r?$)/dmu;
const YAK_PLAIN_VERSION = /^\uFEFF?version:[ \t]*(?<value>[^#\r\n]+?)[ \t]*(?:#[^\r\n]*)?(?=\r?$)/dmu;

// --- [MODELS] --------------------------------------------------------------------------

class ManifestOptions extends Schema.Opaque<ManifestOptions>()(
    Schema.Struct({
        manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        releases: Schema.Array(Schema.Struct({ shipped: Schema.NonEmptyString, unshipped: Schema.NonEmptyString })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        yak: Schema.optionalKey(
            Schema.Struct({
                name: Schema.NonEmptyString,
                source: Schema.optionalKey(Schema.NonEmptyString),
            }),
        ),
    }),
) {}

const YakManifest = Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString });

const YakVersions = Schema.Array(
    Schema.Struct({
        version: Schema.String,
        distributions: Schema.Array(Schema.Struct({ filename: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
);

const Search = Schema.fromJsonString(Schema.Struct({ searchResult: Schema.Array(Schema.Struct({ packages: Schema.Array(Schema.Struct({ version: Schema.String })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const latestSemver = (versions: readonly string[], logText: string) =>
    Array.match(Array.getSuccesses(versions.map(SemVer.parse)), {
        onEmpty: () => null,
        onNonEmpty: (found) => ({ currentVersion: SemVer.format(Array.max(found, SemVer.Order)), logText }),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const DotnetVersionActions = versionActions({
    options: ManifestOptions,
    manifests: (_, { manifests }) => manifests,
    decode: Effect.fnUntraced(function* ({ text, file }) {
        return yield* basename(file) === 'manifest.yml'
            ? Effect.fromResult(Yaml.parse(text)).pipe(
                  Effect.flatMap(Schema.decodeUnknownEffect(YakManifest)),
                  Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} states no version`)),
                  Effect.flatMap(({ version }) =>
                      Option.fromNullishOr((YAK_QUOTED_VERSION.exec(text) ?? YAK_PLAIN_VERSION.exec(text))?.indices?.groups?.['value']).pipe(
                          Option.map(([start, end]) => [text.slice(0, start), version, text.slice(end)] as const),
                          Effect.fromOption,
                          Effect.mapError(() => new Cause.NoSuchElementError(`${file} states no version`)),
                      ),
                  ),
              )
            : Stream.make(text).pipe(
                  Stream.pipeThroughChannel(Xml.decodeString({ positions: true })),
                  Stream.runFold(
                      () => ({ stack: Array.empty<string>(), open: Option.none<readonly [Xml.StartElement, string]>(), found: Option.none<readonly [Xml.StartElement, string]>() }),
                      (state, event) =>
                          Match.value(event).pipe(
                              Match.tag('StartElement', (start) => ({
                                  ...state,
                                  stack: [...state.stack, start.name],
                                  open: Option.liftPredicate([start, ''] as const, () => state.stack.length === 2 && state.stack[1] === 'PropertyGroup' && start.name === 'Version').pipe(Option.orElse(() => state.open)),
                              })),
                              Match.tag('Text', (chunk) => ({ ...state, open: Option.map(state.open, ([start, value]) => [start, `${value}${chunk.text}`] as const) })),
                              Match.tag('EndElement', () => ({
                                  stack: state.stack.slice(0, -1),
                                  open: Option.filter(state.open, () => state.stack.length !== 3),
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
    readRegistry: ({ actions, tree, options: { yak } }, { file }) => {
        const archive = Option.liftPredicate(file, Predicate.isString).pipe(Option.filter(String.isNonEmpty));
        const url = `${(yak?.source ?? 'https://yak.rhino3d.com').replace(/\/+$/u, '')}/versions/${encodeURIComponent(yak?.name ?? actions.projectGraphNode.name)}`;
        const search = ['dotnet', 'package', 'search', actions.projectGraphNode.name, '--exact-match', '--prerelease', '--format', 'json'] as const;
        return yak !== undefined || Option.exists(archive, String.endsWith('.yak'))
            ? HttpClient.get(url).pipe(
                  Effect.flatMap(
                      HttpClientResponse.matchStatus({
                          404: () => Effect.succeed(null),
                          orElse: flow(
                              HttpClientResponse.filterStatusOk,
                              Effect.flatMap(HttpClientResponse.schemaBodyJson(YakVersions)),
                              Effect.map((listed) =>
                                  archive.pipe(
                                      Option.map((path) => basename(path.replaceAll('\\', '/'))),
                                      Option.match({
                                          onNone: () => latestSemver(Array.map(listed, Struct.get('version')), url),
                                          onSome: (name) =>
                                              Array.findFirst(listed, ({ distributions }) => distributions.some(({ filename }) => filename.toLowerCase() === name.toLowerCase())).pipe(
                                                  Option.map(({ version }) => ({ currentVersion: version, logText: `${url} (${name})` })),
                                                  Option.getOrNull,
                                              ),
                                      }),
                                  ),
                              ),
                          ),
                      }),
                  ),
              )
            : run(search, { cwd: tree.root }).pipe(
                  Effect.flatMap(({ stdout }) => Schema.decodeEffect(Search)(stdout)),
                  Effect.map(({ searchResult }) =>
                      latestSemver(
                          searchResult.flatMap(({ packages }) => Array.map(packages, Struct.get('version'))),
                          search.join(' '),
                      ),
                  ),
              );
    },
    updateVersion: Effect.fnUntraced(function* ({ tree, options: { releases }, manifestsToUpdate, decode, read }, newVersion) {
        const version = yield* Effect.fromResult(SemVer.parse(newVersion));
        const written = yield* Effect.forEach(
            manifestsToUpdate,
            Effect.fnUntraced(function* (file) {
                const {
                    manifest: [before, , after],
                } = yield* read(file);
                const updated = `${before}${newVersion}${after}`;
                return yield* decode({ text: updated, file }).pipe(
                    Effect.filterOrFail(
                        ([, reread]) => reread === newVersion,
                        ([, reread]) => new Cause.UnknownError(reread, `${file} states version ${reread} once ${newVersion} is written`),
                    ),
                    Effect.as([file, updated] as const),
                );
            }),
        );
        const moved = yield* Effect.forEach(
            SemVer.isPrerelease(version) ? [] : releases,
            Effect.fnUntraced(function* ({ shipped, unshipped }) {
                const [released, pending] = yield* Effect.all([versionActions.readText(tree, shipped), versionActions.readText(tree, unshipped)]);
                const [rules, comments] = Array.partition(
                    pending.replaceAll('\r\n', '\n').split('\n'),
                    Result.liftPredicate((row: string) => !row.trimStart().startsWith(';'), Function.identity),
                );
                return Option.liftPredicate(rules.join('\n').trim(), String.isNonEmpty).pipe(
                    Option.match({
                        onNone: () => [],
                        onSome: (body) => [
                            [shipped, [released.trimEnd(), `## Release ${SemVer.format(version)}\n\n${body}\n`].filter(String.isNonEmpty).join('\n\n')],
                            [unshipped, comments.map((comment) => `${comment}\n`).join('')],
                        ],
                    }),
                );
            }),
        );
        return [...written, ...moved.flat()].map(([file, content]) => {
            tree.write(file, content);
            return `Updated ${file}`;
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
