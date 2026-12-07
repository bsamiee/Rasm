import { posix } from 'node:path';
import { normalizePath, type Tree } from '@nx/devkit';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { Cause, Effect, Option, Predicate, Schema, Struct } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_FILENAME = '.claude-plugin/plugin.json';
const DEFAULT_MARKETPLACE = '.claude-plugin/marketplace.json';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({ marketplace: Schema.optionalKey(Schema.NonEmptyString) });
const PluginManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString }));
const MarketplaceManifest = Schema.fromJsonString(Schema.Struct({ plugins: Schema.Array(Schema.Struct({ name: Schema.String, source: Schema.Unknown })) }));
const ReleaseHost = Schema.Struct({ hostname: Schema.NonEmptyString });
const NxConfig = Schema.fromJsonString(
    Schema.Struct({
        release: Schema.optionalKey(
            Schema.Struct({
                changelog: Schema.optionalKey(
                    Schema.Struct({
                        projectChangelogs: Schema.optionalKey(Schema.Struct({ createRelease: Schema.optionalKey(Schema.Unknown) })),
                    }),
                ),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = (text: string, manifestPath: string) => Schema.decodeEffect(PluginManifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${manifestPath} states no name and version`)));

const isArchiveSource = (source: unknown): source is Readonly<Record<string, unknown>> => Predicate.isObject(source) && source['source'] === 'archive';

const resolveHostname = (tree: Tree, fallback: string) =>
    Option.fromNullishOr(tree.read('nx.json', 'utf-8')).pipe(
        Option.flatMap(Schema.decodeOption(NxConfig)),
        Option.flatMap(({ release }) => Option.fromUndefinedOr(release?.changelog?.projectChangelogs?.createRelease)),
        Option.filter(Schema.is(ReleaseHost)),
        Option.map(Struct.get('hostname')),
        Option.getOrElse(() => fallback),
    );

const resolveArchiveUrl = Effect.fnUntraced(function* (tree: Tree, pluginName: string, projectName: string, releaseGroupName: string, releaseTagPattern: string, newVersion: string) {
    const [{ ReleaseVersion }, { defaultCreateReleaseProvider }, { extractGitHubRepoSlug }] = yield* Effect.all(
        [
            Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/shared'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx ReleaseVersion') }),
            Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/remote-release-clients/github'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx GitHub release client') }),
            Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/remote-release-clients/extract-repo-slug'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx GitHub repo slug extractor') }),
        ],
        { concurrency: 'unbounded' },
    );
    const hostname = resolveHostname(tree, defaultCreateReleaseProvider.hostname);
    const { stdout } = yield* run(['git', 'remote', 'get-url', 'origin'], { cwd: tree.root });
    const remoteUrl = stdout.trim();
    const slug = yield* Effect.fromNullishOr(extractGitHubRepoSlug(remoteUrl, hostname)).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Failed to extract GitHub owner/repo slug from ${remoteUrl}`)));
    const { gitTag } = new ReleaseVersion({ version: newVersion, releaseTagPattern, projectName, releaseGroupName });
    const encodedTag = gitTag.split('/').map(encodeURIComponent).join('/');
    return `https://${hostname}/${slug}/releases/download/${encodedTag}/${encodeURIComponent(`${pluginName}.zip`)}`;
});

const patchMarketplaceEntry = (text: string, index: number, url: string) => {
    const formattingOptions = versionActions.detectJsonFormatting(text);
    const withUrl = applyEdits(text, modify(text, ['plugins', index, 'source', 'url'], url, { formattingOptions }));
    const withoutSha = applyEdits(withUrl, modify(withUrl, ['plugins', index, 'source', 'sha256'], undefined, { formattingOptions }));
    return applyEdits(withoutSha, modify(withoutSha, ['plugins', index, 'version'], undefined, { formattingOptions }));
};

const planMarketplaceEdit = Effect.fnUntraced(function* ({
    tree,
    marketplacePath,
    pluginName,
    projectName,
    releaseGroupName,
    releaseTagPattern,
    version,
}: {
    readonly tree: Tree;
    readonly marketplacePath: string;
    readonly pluginName: string | undefined;
    readonly projectName: string;
    readonly releaseGroupName: string;
    readonly releaseTagPattern: string;
    readonly version: string;
}) {
    const marketplaceText = tree.read(marketplacePath, 'utf-8');
    if (marketplaceText === null || pluginName === undefined) {
        return Option.none<{ readonly file: string; readonly updated: string }>();
    }
    const marketplace = yield* Schema.decodeEffect(MarketplaceManifest)(marketplaceText).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${marketplacePath} does not decode`)));
    const entryIndex = marketplace.plugins.findIndex(({ name, source }) => name === pluginName && isArchiveSource(source));
    if (entryIndex === -1) {
        return Option.none<{ readonly file: string; readonly updated: string }>();
    }
    const url = yield* resolveArchiveUrl(tree, pluginName, projectName, releaseGroupName, releaseTagPattern, version);
    return Option.some({ file: marketplacePath, updated: patchMarketplaceEntry(marketplaceText, entryIndex, url) });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ClaudeCodeVersionActions = versionActions({
    options: Options,
    manifests: [MANIFEST_FILENAME],
    readVersion: (text, file) => decodeManifest(text, file).pipe(Effect.map(Struct.get('version'))),
    updateVersion: Effect.fnUntraced(function* ({ actions: { projectGraphNode, releaseGroup }, tree, options, manifestPath, manifestsToUpdate }, newVersion) {
        const version = yield* versionActions.requireStableSemver(newVersion, manifestPath(MANIFEST_FILENAME));
        const edits = yield* Effect.forEach(
            manifestsToUpdate,
            Effect.fnUntraced(function* (file) {
                const text = yield* versionActions.readText(tree, file);
                const { name } = yield* decodeManifest(text, file);
                const updated = applyEdits(text, modify(text, ['version'], version, { formattingOptions: versionActions.detectJsonFormatting(text) }));
                const { version: reread } = yield* decodeManifest(updated, file);
                if (reread !== version) {
                    return yield* new Cause.UnknownError(reread, `${file} states version ${reread} once ${version} is written`);
                }
                return { file, name, updated };
            }),
        );
        const marketplacePath = posix.normalize(normalizePath(options.marketplace ?? DEFAULT_MARKETPLACE)).replaceAll(/^\/+|\/+$/gu, '');
        const marketplaceEdit = yield* planMarketplaceEdit({ tree, marketplacePath, pluginName: edits[0]?.name, projectName: projectGraphNode.name, releaseGroupName: releaseGroup.name, releaseTagPattern: releaseGroup.releaseTag.pattern, version });
        return [...edits, ...Option.toArray(marketplaceEdit)].map(({ file, updated }) => {
            tree.write(file, updated);
            return `wrote: ${file}`;
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default ClaudeCodeVersionActions;
