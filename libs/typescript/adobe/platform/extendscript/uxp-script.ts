import { UxpManifest } from '@rasm/uxp/manifest';
import { ScriptEngine } from '#/script-engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpScript = new ScriptEngine({ targets: UxpManifest.engine, awaits: true });

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpScript };
