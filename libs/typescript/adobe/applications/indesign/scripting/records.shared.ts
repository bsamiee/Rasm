import { type Record, Schema, SchemaTransformation, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type FieldName<Host> = Extract<keyof Host, string>;
type Fields<Host, Computed extends string = never> = Partial<Record.ReadonlyRecord<FieldName<Host> | Computed, unknown>>;

// --- [MODELS] --------------------------------------------------------------------------

class Collection extends Schema.Opaque<Collection>()(Schema.Struct({ type: Schema.String, specifier: Schema.OptionFromOptionalKey(Schema.String), length: Schema.Int })) {}
const Count = Schema.Struct({ length: Schema.Int }).pipe(Schema.decodeTo(Schema.Int, SchemaTransformation.transform({ decode: Struct.get('length'), encode: (length) => ({ length }) })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Collection, Count, type FieldName, type Fields };
