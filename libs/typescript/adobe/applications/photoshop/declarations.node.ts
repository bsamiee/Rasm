import type { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const PhotoshopDeclarations = { root: '@types/photoshop', lib: base.compilerOptions.lib.filter((name) => name !== 'dom') } as const satisfies Parameters<TypeScriptDeclarations['Service']['load']>[0];

// --- [EXPORTS] -------------------------------------------------------------------------

export { PhotoshopDeclarations };
