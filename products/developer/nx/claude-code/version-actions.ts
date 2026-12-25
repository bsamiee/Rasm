import { posix } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Schema } from 'effect';
import { ClaudeCodeManifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeArchive = Schema.decodeUnknownOption(Schema.Struct({ source: Schema.Literal('archive'), url: Schema.URLFromString }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const ClaudeCodeVersionActions = versionActions({ options: Schema.Struct({ marketplace: ClaudeCodeManifest.MarketplaceFile }), manifests: [ClaudeCodeManifest.file], manifest: ClaudeCodeManifest.Json, stable: true })({
    readVersion: ({ manifest, file }) => Effect.fromNullishOr(manifest.version).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: 'version' }, file))),
    writeVersion: ({ text }, version) => NxWorkspace.editJson(text, [[['version'], version]]),
    updateVersion: Effect.fnUntraced(
        function* ({ manifest: { name }, options: { marketplace }, readText, assetUrl }, version) {
            const text = yield* readText(marketplace);
            const { plugins } = yield* NxWorkspace.decode(ClaudeCodeManifest.Marketplace, marketplace)(text);
            const { index, archive } = yield* Effect.fromOption(Array.findFirst(plugins, (row, position) => (row.name === name ? Option.map(decodeArchive(row.source), ({ url }) => ({ index: position, archive: decodeURIComponent(posix.basename(url.pathname)) })) : Option.none())));
            const url = yield* assetUrl(version, archive);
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
