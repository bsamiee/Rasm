import { paths } from '@rasm/nx/paths';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Cause, Effect, Option, Predicate, Schema, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = '.claude-plugin/plugin.json';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ marketplace: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('.claude-plugin/marketplace.json'))) });
const PluginManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString }));
const MarketplaceManifest = Schema.fromJsonString(Schema.Struct({ plugins: Schema.Array(Schema.Struct({ name: Schema.String, source: Schema.Unknown })) }));
const Archive = Schema.Struct({ source: Schema.Literal('archive') });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = (text: string, file: string) => Schema.decodeEffect(PluginManifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} states no name and version`)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const ClaudeCodeVersionActions = versionActions({
    options: Options,
    manifests: [MANIFEST],
    readVersion: ({ text, file }) => decodeManifest(text, file).pipe(Effect.map(Struct.get('version'))),
    updateVersion: Effect.fnUntraced(function* ({ actions: { projectGraphNode, releaseGroup }, tree, options, manifestPath, manifestsToUpdate }, newVersion) {
        const version = yield* versionActions.requireStableSemver(newVersion, manifestPath(MANIFEST));
        const marketplace = paths.normalizeRoot(options.marketplace);
        const edits = yield* Effect.forEach(
            manifestsToUpdate,
            Effect.fnUntraced(function* (file) {
                const text = yield* versionActions.readText(tree, file);
                const { name } = yield* decodeManifest(text, file);
                const updated = applyEdits(text, modify(text, ['version'], version, {}));
                yield* decodeManifest(updated, file).pipe(
                    Effect.filterOrFail(
                        (written) => written.version === version,
                        (written) => new Cause.UnknownError(written.version, `${file} states version ${written.version} once ${version} is written`),
                    ),
                );
                return { file, name, updated };
            }),
        );
        const listed = yield* Effect.gen(function* () {
            const [text, { name }] = yield* Effect.all([Effect.fromNullishOr(tree.read(marketplace, 'utf-8')), Effect.fromNullishOr(edits[0])]);
            const { plugins } = yield* Schema.decodeEffect(MarketplaceManifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${marketplace} does not decode`)));
            const index = yield* Effect.fromOption(Array.findFirstIndex(plugins, (row) => row.name === name && Schema.is(Archive)(row.source)));
            const [{ ReleaseVersion }, { GithubRemoteReleaseClient }] = yield* Effect.all(
                [
                    Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/shared'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx ReleaseVersion') }),
                    Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/remote-release-clients/github'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx GitHub release client') }),
                ],
                { concurrency: 'unbounded' },
            );
            const { hostname, slug } = yield* Effect.fromNullishOr(GithubRemoteReleaseClient.resolveRepoData(releaseGroup.changelog !== false && Predicate.isObject(releaseGroup.changelog.createRelease) ? releaseGroup.changelog.createRelease : false)).pipe(
                Effect.mapError((cause) => new Cause.UnknownError(cause, `${marketplace}: origin names no GitHub repository`)),
            );
            const { gitTag } = new ReleaseVersion({ version, releaseTagPattern: releaseGroup.releaseTag.pattern, projectName: projectGraphNode.name, releaseGroupName: releaseGroup.name });
            return {
                file: marketplace,
                updated: (
                    [
                        [['source', 'url'], `https://${hostname}/${slug}/releases/download/${gitTag.split('/').map(encodeURIComponent).join('/')}/${encodeURIComponent(`${name}.zip`)}`],
                        [['source', 'sha256'], undefined],
                        [['version'], undefined],
                    ] as const
                ).reduce<string>((edited, [path, value]) => applyEdits(edited, modify(edited, ['plugins', index, ...path], value, {})), text),
            };
        }).pipe(Effect.catchNoSuchElement);
        return [...edits, ...Option.toArray(listed)].map(({ file, updated }) => {
            tree.write(file, updated);
            return `wrote: ${file}`;
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default ClaudeCodeVersionActions;
