import { join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { type DeclarationSource, readTypeScript } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };
import { Effect, Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const source = { root: 'indesign-uxp-types/flat', types: ['indesign-uxp-types'], enumeration: Option.some('Enumeration') } as const satisfies Pick<DeclarationSource, 'root' | 'types' | 'enumeration'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const inline = readTypeScript(Option.none(), join(import.meta.dirname, '..', 'node_modules')).pipe(
    Effect.flatMap((open) => open({ ...source, lib: base.compilerOptions.lib, preamble: '' })),
    Effect.flatMap((declarations) => declarations.model),
    Effect.flatMap(Schema.encodeEffect(Schema.fromJsonString(Declaration.Model))),
    Effect.orDie,
    Effect.scoped,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { inline, source };
