import { Declaration } from '@rasm/object-model/declaration';
import { Effect, Record, Schema, Struct } from 'effect';
import { readReference } from '#/reference.node' with { type: 'macro' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeClasses = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Declaration.cases.Class)));
const AfterEffectsDeclarations = Effect.promise(() => Promise.resolve(readReference())).pipe(
    Effect.flatMap(decodeClasses),
    Effect.map((classes) => Declaration.catalog(Record.fromIterableBy(classes, Struct.get('name')))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsDeclarations };
