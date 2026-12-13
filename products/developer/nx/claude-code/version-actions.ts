import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Predicate, Schema } from 'effect';
import { Manifest } from '#/manifest';
import { Marketplace } from '#/marketplace';

// --- [MODELS] --------------------------------------------------------------------------

const isArchive = Schema.is(Schema.Struct({ source: Schema.Literal('archive') }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const ClaudeCodeVersionActions = versionActions({
    options: Schema.Struct({ marketplace: Marketplace.Location }),
    manifests: [Manifest.file],
    decode: ({ text, file }) => NxWorkspace.decode(Manifest.Json, file)(text),
})({
    readVersion: ({ manifest, file }) => Effect.fromNullishOr(manifest.version).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'version' }, file))),
    writeVersion: ({ text, file }, next) => Effect.map(versionActions.requireStableSemver(next, file), (version) => NxWorkspace.editJson(text, [[['version'], version]])),
    updateVersion: Effect.fnUntraced(
        function* ({ actions: { projectGraphNode, releaseGroup }, tree, options: { marketplace }, read }, version) {
            const [
                text,
                {
                    manifest: { name },
                },
            ] = yield* Effect.all([versionActions.readText(tree, marketplace), read()]);
            const index = yield* Effect.flatMap(NxWorkspace.decode(Marketplace.Json, marketplace)(text), ({ plugins }) => Effect.fromOption(Array.findFirstIndex(plugins, (row) => row.name === name && isArchive(row.source))));
            const [{ ReleaseVersion }, { GithubRemoteReleaseClient }] = yield* Effect.promise(() => Promise.all([import('nx/src/command-line/release/utils/shared'), import('nx/src/command-line/release/utils/remote-release-clients/github')]));
            const { hostname, slug } = yield* Effect.fromNullishOr(GithubRemoteReleaseClient.resolveRepoData(releaseGroup.changelog !== false && Predicate.isObject(releaseGroup.changelog.createRelease) ? releaseGroup.changelog.createRelease : false)).pipe(
                Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'GitHub repository of the origin remote' }, marketplace)),
            );
            const { gitTag } = new ReleaseVersion({ version, releaseTagPattern: releaseGroup.releaseTag.pattern, projectName: projectGraphNode.name, releaseGroupName: releaseGroup.name });
            const url = `https://${hostname}/${slug}/releases/download/${gitTag.split('/').map(encodeURIComponent).join('/')}/${encodeURIComponent(`${name}.zip`)}`;
            return [
                {
                    file: marketplace,
                    text: NxWorkspace.editJson(text, [
                        [['plugins', index, 'source', 'url'], url],
                        [['plugins', index, 'source', 'sha256'], undefined],
                        [['plugins', index, 'version'], undefined],
                    ]),
                },
            ];
        },
        Effect.catchNoSuchElement,
        Effect.map(Option.getOrElse(Array.empty)),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default ClaudeCodeVersionActions;
