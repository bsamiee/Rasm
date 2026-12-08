import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations';
import { Effect, Schema } from 'effect';
import { InDesignDeclarations } from '#/scripting/declarations.node';

// --- [MODELS] --------------------------------------------------------------------------

const ModelJson = Schema.fromJsonString(Declaration.Model);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readModel = (): string =>
    Effect.fromNullishOr(findPackageJSON('.', import.meta.url)).pipe(
        Effect.flatMap((manifest) => TypeScriptDeclarations.open(join(dirname(manifest), 'node_modules'))),
        Effect.flatMap((reader) => reader.load(InDesignDeclarations)),
        Effect.flatMap((declarations) => declarations.model),
        Effect.flatMap(Schema.encodeEffect(ModelJson)),
        Effect.orDie,
        Effect.scoped,
        Effect.runSync,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readModel };
