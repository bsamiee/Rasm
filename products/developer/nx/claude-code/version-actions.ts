import { NxError } from '@rasm/nx/errors';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const isArchive = Schema.is(Schema.Struct({ source: Schema.Literal('archive') }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const ClaudeCodeVersionActions: versionActions['Class'] = versionActions({ options: Schema.Struct({ marketplace: Manifest.Marketplace.Location }), manifests: [Manifest.file], decode: ({ text, file }) => NxWorkspace.decode(Manifest.Json, file)(text) })({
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
            const index = yield* Effect.flatMap(NxWorkspace.decode(Manifest.Marketplace.Json, marketplace)(text), ({ plugins }) => Effect.fromOption(Array.findFirstIndex(plugins, (row) => row.name === name && isArchive(row.source))));
            const { hostname, slug } = yield* Release.githubRepo(releaseGroup, marketplace);
            const gitTag = Release.gitTag({ version, releaseTagPattern: releaseGroup.releaseTag.pattern, projectName: projectGraphNode.name, releaseGroupName: releaseGroup.name });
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
