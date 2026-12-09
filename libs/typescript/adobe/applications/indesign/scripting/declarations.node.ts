import type { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const InDesignDeclarations = { root: 'indesign-uxp-types/flat', types: ['indesign-uxp-types'], lib: base.compilerOptions.lib.filter((name) => name !== 'dom'), enumeration: 'Enumeration' } as const satisfies Parameters<TypeScriptDeclarations['load']>[0];

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignDeclarations };
