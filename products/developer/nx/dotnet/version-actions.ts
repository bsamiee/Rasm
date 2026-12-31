import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Function, Result, Schema, SemVer, String, Struct } from 'effect';
import { MSBuild } from '#/msbuild';

// --- [TYPES] ---------------------------------------------------------------------------

const ManifestOptions = Schema.Struct({ manifests: NxWorkspace.listOf(Schema.NonEmptyString), releases: NxWorkspace.listOf(Schema.Struct({ shipped: Schema.NonEmptyString, unshipped: Schema.NonEmptyString })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSearch = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ searchResult: Schema.Array(Schema.Struct({ packages: Schema.Array(Schema.Struct({ version: Schema.String })) })) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const DotnetVersionActions = versionActions({ options: ManifestOptions, manifests: ({ manifests }) => manifests, manifest: MSBuild.version.decode })({
    readVersion: MSBuild.version.read,
    readRegistry: ({ actions, tree }) => {
        const search = ['dotnet', 'package', 'search', actions.projectGraphNode.name, '--exact-match', '--prerelease', '--format', 'json'] as const;
        return runProcess(search, { cwd: tree.root }).pipe(
            Effect.flatMap(({ stdout }) => decodeSearch(stdout)),
            Effect.map(({ searchResult }) => ({ versions: searchResult.flatMap(({ packages }) => packages.map(Struct.get('version'))), logText: search.join(' ') })),
        );
    },
    writeVersion: MSBuild.version.write,
    updateVersion: Effect.fnUntraced(function* ({ options: { releases }, readText }, newVersion) {
        const version = yield* Effect.fromResult(SemVer.parse(newVersion));
        const changes = yield* Effect.forEach(
            SemVer.isPrerelease(version) ? [] : releases,
            Effect.fnUntraced(function* ({ shipped, unshipped }) {
                const [released, pending] = yield* Effect.all([readText(shipped), readText(unshipped)]);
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
        return changes.flat();
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default DotnetVersionActions;
