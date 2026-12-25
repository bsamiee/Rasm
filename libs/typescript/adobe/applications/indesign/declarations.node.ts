import type { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };
import typings from 'indesign-uxp-types/package.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const InDesignDeclarations = { root: `${typings.name}/flat`, types: [typings.name], lib: base.compilerOptions.lib.filter((name) => name !== 'dom'), enumeration: 'Enumeration' } as const satisfies Parameters<TypeScriptDeclarations['Service']['load']>[0];

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignDeclarations };
