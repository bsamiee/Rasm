import type { readTypeScript } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };
import type { Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const source = { root: '@adobe/premierepro', lib: base.compilerOptions.lib.filter((name) => name !== 'dom') } as const satisfies Parameters<Effect.Success<ReturnType<typeof readTypeScript>>>[0];

// --- [EXPORTS] -------------------------------------------------------------------------

export { source };
