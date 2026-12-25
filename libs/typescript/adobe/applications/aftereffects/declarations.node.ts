import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { Effect, Schema } from 'effect';
import { reference } from '#/dist/reference';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeClasses = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Declaration.cases.Class)));
const AfterEffectsDeclarations = Effect.suspend(() => decodeClasses(reference)).pipe(Effect.map(DeclarationCatalog.of));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsDeclarations };
