import { UxpManifest } from '@rasm/uxp/manifest';
import { ScriptCompiler } from '#/script-compiler';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpScript = new ScriptCompiler({ targets: UxpManifest.engine, async: true });

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpScript };
