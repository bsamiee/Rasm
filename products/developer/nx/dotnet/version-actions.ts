import { MSBuild } from '@rasm/nx/msbuild';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Function, Result, Schema, SemVer, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const ManifestOptions = Schema.Struct({ manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), releases: Schema.Array(Schema.Struct({ shipped: Schema.NonEmptyString, unshipped: Schema.NonEmptyString })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const decodeSearch = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ searchResult: Schema.Array(Schema.Struct({ packages: Schema.Array(Schema.Struct({ version: Schema.String })) })) })));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const DotnetVersionActions: versionActions['Class'] = versionActions({ options: ManifestOptions, manifests: (_, { manifests }) => manifests, decode: MSBuild.version.decode })({
    readVersion: MSBuild.version.read,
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
    writeVersion: MSBuild.version.write,
    updateVersion: Effect.fnUntraced(function* ({ tree, options: { releases } }, newVersion) {
        const version = yield* Effect.fromResult(SemVer.parse(newVersion));
        const moved = yield* Effect.forEach(
            SemVer.isPrerelease(version) ? [] : releases,
            Effect.fnUntraced(function* ({ shipped, unshipped }) {
                const [released, pending] = yield* Effect.all([versionActions.readText(tree, shipped), versionActions.readText(tree, unshipped)]);
                const [rules, comments] = Array.partition(
                    String.linesIterator(pending),
                    Result.liftPredicate((row: string) => !row.trimStart().startsWith(';'), Function.identity),
                );
                const body = rules.join('\n').trim();
                return String.isNonEmpty(body)
                    ? [
                          { file: shipped, text: [released.trimEnd(), `## Release ${SemVer.format(version)}\n\n${body}\n`].filter(String.isNonEmpty).join('\n\n') },
                          { file: unshipped, text: comments.map((comment) => `${comment}\n`).join('') },
                      ]
                    : [];
            }),
        );
        return moved.flat();
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
