import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { readTypeScript } from '@rasm/object-model/typescript-declarations.node';
import base from '@rasm/uxp/tsconfig.base.json' with { type: 'json' };
import { Effect, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const source = { root: 'indesign-uxp-types/flat', types: ['indesign-uxp-types'], lib: base.compilerOptions.lib.filter((name) => name !== 'dom'), enumeration: 'Enumeration' } as const satisfies Parameters<Effect.Success<ReturnType<typeof readTypeScript>>>[0];

// --- [MODELS] --------------------------------------------------------------------------

const ModelJson = Schema.fromJsonString(Declaration.Model);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readModel = (): string =>
    Effect.fromNullishOr(findPackageJSON('.', import.meta.url)).pipe(
        Effect.flatMap((manifest) => readTypeScript(join(dirname(manifest), 'node_modules'))),
        Effect.flatMap((open) => open(source)),
        Effect.flatMap((declarations) => declarations.model),
        Effect.flatMap(Schema.encodeEffect(ModelJson)),
        Effect.orDie,
        Effect.scoped,
        Effect.runSync,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readModel, source };
