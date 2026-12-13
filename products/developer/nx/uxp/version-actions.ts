import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Effect, Schema, SemVer } from 'effect';
import { locateManifests } from '#/locate-manifests';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpVersionActions: versionActions['Class'] = versionActions({
    options: Schema.Struct({}),
    manifests: [UxpManifest.file],
    decode: ({ text, file }) => locateManifests.decode(file)(text),
})({
    readVersion: ({ manifest }) => manifest.version.pipe(SemVer.format, Effect.succeed),
    readRegistry: () => Effect.succeed({ currentVersion: null, logText: 'Adobe Developer Distribution has no read API' }),
    writeVersion: ({ text, file }, next) => Effect.map(versionActions.requireStableSemver(next, file), (version) => NxWorkspace.editJson(text, [[['version'], version]])),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UxpVersionActions;
