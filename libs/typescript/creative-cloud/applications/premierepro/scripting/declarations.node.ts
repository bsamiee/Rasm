import type { DeclarationSource } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };
import { Option } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const source = { root: '@adobe/premierepro', types: [], lib: base.compilerOptions.lib.filter((name) => name !== 'dom'), enumeration: Option.none<string>() } as const satisfies Pick<DeclarationSource, 'root' | 'types' | 'lib' | 'enumeration'>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { source };
