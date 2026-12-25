import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { Effect, Schema } from 'effect';
import { readReference } from '#/reference.node' with { type: 'macro' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeClasses = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Declaration.cases.Class)));
const AfterEffectsDeclarations = Effect.promise(() => Promise.resolve(readReference())).pipe(Effect.flatMap(decodeClasses), Effect.map(DeclarationCatalog.of));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsDeclarations };
