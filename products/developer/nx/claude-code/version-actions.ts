import { readNxJson } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, Option, Schema, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = '.claude-plugin/plugin.json';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ marketplace: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('.claude-plugin/marketplace.json'))) });
const PluginManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString }));
const MarketplaceManifest = Schema.fromJsonString(Schema.Struct({ plugins: Schema.Array(Schema.Struct({ name: Schema.String, source: Schema.Unknown })) }));
const Archive = Schema.Struct({ source: Schema.Literal('archive') });
const ReleaseHost = Schema.Struct({ release: Schema.Struct({ changelog: Schema.Struct({ projectChangelogs: Schema.Struct({ createRelease: Schema.Struct({ hostname: Schema.NonEmptyString }) }) }) }) });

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
                const updated = applyEdits(text, modify(text, ['version'], version, { formattingOptions: versionActions.detectJsonFormatting(text) }));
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
            const [{ ReleaseVersion }, { defaultCreateReleaseProvider }, { extractGitHubRepoSlug }] = yield* Effect.all(
                [
                    Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/shared'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx ReleaseVersion') }),
                    Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/remote-release-clients/github'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx GitHub release client') }),
                    Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/remote-release-clients/extract-repo-slug'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx GitHub repo slug extractor') }),
                ],
                { concurrency: 'unbounded' },
            );
            const hostname = Option.match(Schema.decodeUnknownOption(ReleaseHost)(readNxJson(tree)), { onNone: () => defaultCreateReleaseProvider.hostname, onSome: ({ release }) => release.changelog.projectChangelogs.createRelease.hostname });
            const remote = (yield* run(['git', 'remote', 'get-url', 'origin'], { cwd: tree.root })).stdout.trim();
            const slug = yield* Effect.fromNullishOr(extractGitHubRepoSlug(remote, hostname)).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Failed to extract GitHub owner/repo slug from ${remote}`)));
            const { gitTag } = new ReleaseVersion({ version, releaseTagPattern: releaseGroup.releaseTag.pattern, projectName: projectGraphNode.name, releaseGroupName: releaseGroup.name });
            const formattingOptions = versionActions.detectJsonFormatting(text);
            return {
                file: marketplace,
                updated: (
                    [
                        [['source', 'url'], `https://${hostname}/${slug}/releases/download/${gitTag.split('/').map(encodeURIComponent).join('/')}/${encodeURIComponent(`${name}.zip`)}`],
                        [['source', 'sha256'], undefined],
                        [['version'], undefined],
                    ] as const
                ).reduce<string>((current, [path, value]) => applyEdits(current, modify(current, ['plugins', index, ...path], value, { formattingOptions })), text),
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
