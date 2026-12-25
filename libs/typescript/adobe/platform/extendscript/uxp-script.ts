import { UxpManifest } from '@rasm/uxp/manifest';
import { Base64 } from 'effect/encoding';
import { ScriptEngine } from '#/script-engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpScript = new ScriptEngine({ targets: UxpManifest.engine, offset: 0, awaits: true, wrap: (lowered, _, map) => `${lowered}\n//# sourceMappingURL=data:application/json;base64,${Base64.encode(map)}` });

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpScript };
