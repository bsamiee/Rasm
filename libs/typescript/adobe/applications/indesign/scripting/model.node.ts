import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { Declaration } from '@rasm/object-model/declaration';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Effect, Schema } from 'effect';
import { InDesignDeclarations } from '#/scripting/declarations.node';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeModel = Schema.encodeEffect(Declaration.ModelJson);
const readModel = (): string =>
    Effect.fromNullishOr(findPackageJSON('.', import.meta.url)).pipe(
        Effect.flatMap((manifest) => TypeScriptDeclarations.open(join(dirname(manifest), 'node_modules'))),
        Effect.flatMap((reader) => reader.load(InDesignDeclarations)),
        Effect.flatMap((declarations) => declarations.model),
        Effect.flatMap(encodeModel),
        Effect.orDie,
        Effect.scoped,
        Effect.runSync,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { readModel };
