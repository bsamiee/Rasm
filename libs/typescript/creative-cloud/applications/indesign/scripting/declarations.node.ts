import { join } from 'node:path';
import { readTypeScript } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };
import { Effect, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readDeclarations = Effect.fnUntraced(function* () {
    const open = yield* readTypeScript(Option.none(), join(import.meta.dirname, '..', 'node_modules'));
    const source = yield* open({ root: 'indesign-uxp-types/flat', types: ['indesign-uxp-types'], lib: base.compilerOptions.lib, preamble: '', enumeration: Option.some('Enumeration') });
    return yield* source.model;
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readDeclarations };
