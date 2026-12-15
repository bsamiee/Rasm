import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, Function, Match, Option, Result, Schema, SemVer, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const START_TAG = /^<(?:[^"'>]|"[^"]*"|'[^']*')*>/v;
const VERSION_BODY = /^(?:<!--[\s\S]*?-->|[^<])*?(?=<\/Version\s*>)/v;

// --- [MODELS] --------------------------------------------------------------------------

class ManifestOptions extends Schema.Opaque<ManifestOptions>()(
    Schema.Struct({ manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), releases: Schema.Array(Schema.Struct({ shipped: Schema.NonEmptyString, unshipped: Schema.NonEmptyString })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
) {}

const decodeSearch = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ searchResult: Schema.Array(Schema.Struct({ packages: Schema.Array(Schema.Struct({ version: Schema.String })) })) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Effect.fnUntraced(function* ({ text, file }: { readonly text: string; readonly file: string }) {
    return yield* Stream.make(text).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ positions: true })),
        Stream.runFold(
            () => ({ stack: Array.empty<string>(), open: Option.none<readonly [Xml.StartElement, string]>(), found: Option.none<readonly [Xml.StartElement, string]>() }),
            (state, event) =>
                Match.value(event).pipe(
                    Match.tag('StartElement', (start) => ({ ...state, stack: [...state.stack, start.name], open: state.stack.length === 2 && state.stack[1] === 'PropertyGroup' && start.name === 'Version' ? Option.some([start, ''] as const) : state.open })),
                    Match.tag('Text', (chunk) => ({ ...state, open: Option.map(state.open, ([start, value]) => [start, `${value}${chunk.text}`] as const) })),
                    Match.tag('EndElement', () => ({ stack: state.stack.slice(0, -1), open: state.stack.length === 3 ? Option.none() : state.open, found: Option.filter(state.open, ([, value]) => state.stack.length === 3 && String.isNonEmpty(value.trim())).pipe(Option.orElse(() => state.found)) })),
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
            Option.fromNullishOr([Number(text.startsWith('\uFEFF')), ...Array.fromIterable(text.matchAll(/\r\n|\r|\n/gv)).map((match) => match.index + match[0].length)][line - 1]).pipe(
                Option.map((lineStart) => lineStart + column - 1),
                Option.flatMap((tag) => Option.fromNullishOr(START_TAG.exec(text.slice(tag))?.[0]).pipe(Option.map((opening) => tag + opening.length))),
                Option.flatMap((body) => Option.fromNullishOr(VERSION_BODY.exec(text.slice(body))?.[0]).pipe(Option.map((inner) => [text.slice(0, body), value.trim(), text.slice(body + inner.length)] as const))),
                Effect.fromOption,
                Effect.mapError(() => new Cause.NoSuchElementError(`${file}: no closing Version tag in PropertyGroup`)),
            ),
        ),
    );
});

const readVersion = ({ manifest: [, version] }: { readonly manifest: readonly [string, string, string] }) => Effect.succeed(version);
const writeVersion = ({ manifest: [before, , after] }: { readonly manifest: readonly [string, string, string] }, version: string) => Effect.succeed(`${before}${version}${after}`);
const ProjectVersion = { decode, readVersion, writeVersion } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const DotnetVersionActions: versionActions['Class'] & typeof ProjectVersion = Object.assign(
    versionActions({ options: ManifestOptions, manifests: (_, { manifests }) => manifests, decode })({
        readVersion,
        readRegistry: ({ actions, tree }) => {
            const search = ['dotnet', 'package', 'search', actions.projectGraphNode.name, '--exact-match', '--prerelease', '--format', 'json'] as const;
            return run(search, { cwd: tree.root }).pipe(
                Effect.flatMap(({ stdout }) => decodeSearch(stdout)),
                Effect.map(({ searchResult }) =>
                    Release.latestSemver(
                        searchResult.flatMap(({ packages }) => Array.map(packages, Struct.get('version'))),
                        search.join(' '),
                    ),
                ),
            );
        },
        writeVersion,
        updateVersion: Effect.fnUntraced(function* ({ tree, options: { releases } }, newVersion) {
            const version = yield* Effect.fromResult(SemVer.parse(newVersion));
            const moved = yield* Effect.forEach(
                SemVer.isPrerelease(version) ? [] : releases,
                Effect.fnUntraced(function* ({ shipped, unshipped }) {
                    const [released, pending] = yield* Effect.all([versionActions.readText(tree, shipped), versionActions.readText(tree, unshipped)]);
                    const [rules, comments] = Array.partition(
                        pending.replaceAll('\r\n', '\n').split('\n'),
                        Result.liftPredicate((row: string) => !row.trimStart().startsWith(';'), Function.identity),
                    );
                    return Option.toArray(Option.liftPredicate(rules.join('\n').trim(), String.isNonEmpty)).flatMap((body) => [
                        { file: shipped, text: [released.trimEnd(), `## Release ${SemVer.format(version)}\n\n${body}\n`].filter(String.isNonEmpty).join('\n\n') },
                        { file: unshipped, text: comments.map((comment) => `${comment}\n`).join('') },
                    ]);
                }),
            );
            return moved.flat();
        }),
    }),
    ProjectVersion,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
