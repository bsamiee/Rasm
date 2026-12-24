import { posix } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Schema } from 'effect';
import { Manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeArchive = Schema.decodeUnknownOption(Schema.Struct({ source: Schema.Literal('archive'), url: Schema.NonEmptyString }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const ClaudeCodeVersionActions: versionActions['Class'] = versionActions({ options: Schema.Struct({ marketplace: Manifest.MarketplaceFile }), manifests: [Manifest.file], decode: ({ text, file }) => NxWorkspace.decode(Manifest.Json, file)(text) })({
    readVersion: ({ manifest, file }) => Effect.fromNullishOr(manifest.version).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'version' }, file))),
    writeVersion: ({ text, file }, next) => Effect.map(versionActions.requireStableSemver(next, file), (version) => NxWorkspace.editJson(text, [[['version'], version]])),
    updateVersion: Effect.fnUntraced(
        function* ({ manifest: { name } }, version, { actions: { projectGraphNode, releaseGroup }, tree, options: { marketplace } }) {
            const text = yield* versionActions.readText(tree, marketplace);
            const { plugins } = yield* NxWorkspace.decode(Manifest.Marketplace, marketplace)(text);
            const { index, archive } = yield* Effect.fromOption(Array.findFirst(plugins, (row, at) => (row.name === name ? Option.map(decodeArchive(row.source), (source) => ({ index: at, archive: posix.basename(source.url) })) : Option.none())));
            const { hostname, slug } = yield* Release.githubRepo(releaseGroup, marketplace);
            const gitTag = Release.gitTag({ version, releaseTagPattern: releaseGroup.releaseTag.pattern, projectName: projectGraphNode.name, releaseGroupName: releaseGroup.name });
            const url = `https://${hostname}/${slug}/releases/download/${gitTag.split('/').map(encodeURIComponent).join('/')}/${archive}`;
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
