import { versionActions } from '@rasm/nx/release';
import { Effect, Struct } from 'effect';
import { MANIFEST, restated, versioned } from '#/workspace';

// --- [COMPOSITION] ---------------------------------------------------------------------

class CmakeVersionActions extends versionActions({ manifest: MANIFEST, read: (text, at) => Effect.map(versioned(text, at), Struct.get('value')), write: restated }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export default CmakeVersionActions;
