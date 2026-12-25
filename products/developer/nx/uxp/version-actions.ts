import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Schema, SemVer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const UxpVersionActions = versionActions({ options: Schema.Struct({}), manifests: [UxpManifest.file], manifest: UxpManifest.Package, stable: true })({
    readVersion: ({ manifest }) => SemVer.format(manifest.version),
    readRegistry: () => ({ currentVersion: null, logText: 'Adobe Developer Distribution has no read API' }),
    writeVersion: ({ text }, version) => NxWorkspace.editJson(text, [[['version'], version]]),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default UxpVersionActions;
