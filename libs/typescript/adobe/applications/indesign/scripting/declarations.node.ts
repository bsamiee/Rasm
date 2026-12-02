import { join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { type DeclarationSource, readTypeScript } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };
import { Effect, Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const source = { root: 'indesign-uxp-types/flat', types: ['indesign-uxp-types'], lib: base.compilerOptions.lib.filter((name) => name !== 'dom'), enumeration: Option.some('Enumeration') } as const satisfies Pick<DeclarationSource, 'root' | 'types' | 'lib' | 'enumeration'>;

// --- [MODELS] --------------------------------------------------------------------------

const ModelJson = Schema.fromJsonString(Declaration.Model);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readModel = (): string =>
    readTypeScript(Option.none(), join(import.meta.dirname, '..', 'node_modules')).pipe(
        Effect.flatMap((open) => open({ ...source, preamble: '' })),
        Effect.flatMap((declarations) => declarations.model),
        Effect.flatMap(Schema.encodeEffect(ModelJson)),
        Effect.orDie,
        Effect.scoped,
        Effect.runSync,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readModel, source };
