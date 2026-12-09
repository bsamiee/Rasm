import type { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PremiereDeclarations = { root: '@adobe/premierepro', lib: base.compilerOptions.lib.filter((name) => name !== 'dom') } as const satisfies Parameters<TypeScriptDeclarations['load']>[0];

// --- [EXPORTS] -------------------------------------------------------------------------

export { PremiereDeclarations };
