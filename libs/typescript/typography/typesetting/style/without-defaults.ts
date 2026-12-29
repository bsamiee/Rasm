import { type Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface WithoutDefault extends Struct.Lambda {
    <S extends Schema.Constraint>(field: { readonly schema: S }): S;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly schema: infer S } ? S : never;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const withoutDefaults = Struct.map(Struct.lambda<WithoutDefault>((field) => field.schema));

// --- [EXPORTS] -------------------------------------------------------------------------

export { withoutDefaults };
