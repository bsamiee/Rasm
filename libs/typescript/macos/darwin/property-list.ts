import { type DateTime, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type PropertyList<Leaf = never> = string | number | bigint | boolean | Uint8Array | DateTime.DateTime | Leaf | readonly PropertyList<Leaf>[] | { readonly [key: string]: PropertyList<Leaf> };

const nested = Schema.suspend((): Schema.Codec<PropertyList> => PropertyList);
const PropertyList: Schema.Codec<PropertyList> = Schema.Union([Schema.String, Schema.Finite, Schema.BigInt, Schema.Boolean, Schema.Uint8Array, Schema.DateTimeUtc, Schema.DateTimeZoned, Schema.Array(nested), Schema.Record(Schema.String, nested)]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PropertyList };
