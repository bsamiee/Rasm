import { versionActions } from '@rasm/nx/versioning';
import { Effect, Struct } from 'effect';
import { findVersion, MANIFEST, writeVersion } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

class CmakeVersionActions extends versionActions({ manifest: MANIFEST, read: (text, at) => Effect.map(findVersion(text, at), Struct.get('value')), write: writeVersion }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export default CmakeVersionActions;
