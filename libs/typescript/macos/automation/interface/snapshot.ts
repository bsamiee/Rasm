import { Schema, Struct } from 'effect';
import { InterfaceElement } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

interface OptionFromOptionalKey extends Struct.Lambda {
    <S extends Schema.Constraint>(self: S): Schema.OptionFromOptionalKey<S>;
    readonly '~lambda.out': this['~lambda.in'] extends Schema.Constraint ? Schema.OptionFromOptionalKey<this['~lambda.in']> : never;
}

const { container, control } = InterfaceElement.cases;
const optional = Struct.lambda<OptionFromOptionalKey>(Schema.OptionFromOptionalKey);
const Condition = Schema.TaggedUnion({ value: { at: InterfaceElement.Locator, value: InterfaceElement.Scalar }, documents: { held: Schema.Boolean }, modal: { at: Schema.optionalKey(InterfaceElement.Locator) } });
const Control = Schema.Struct({ ...Struct.pick(control.fields, ['kind', 'positional']), role: Schema.String, ...Struct.map(InterfaceElement.Description.fields, optional), options: Schema.String.pipe(Schema.Array, optional), ...Struct.Record(['opens', 'alternate', 'parent'], optional(InterfaceElement.Locator)) });

class InterfaceSnapshot extends Schema.Opaque<InterfaceSnapshot>()(
    Schema.Struct({
        build: optional(Schema.String),
        container: InterfaceElement.Locator,
        ...Struct.pick(container.fields, ['kind', 'modal', 'truncated']),
        title: optional(Schema.String),
        layer: optional(Schema.Int),
        size: optional(InterfaceElement.Point),
        ...Struct.Record(['default', 'cancel', 'close'], optional(InterfaceElement.Locator)),
        opened: Schema.DateTimeUtcFromString,
        at: Schema.DateTimeUtcFromString,
        opener: optional(Schema.Struct({ container: InterfaceElement.Locator, control: InterfaceElement.Locator })),
        documents: Schema.Array(Schema.String),
        conditions: Schema.Array(Condition),
        controls: Schema.Record(InterfaceElement.Locator, Control),
        layout: Schema.Record(InterfaceElement.Locator, InterfaceElement.Frame),
        values: Schema.Record(InterfaceElement.Locator, InterfaceElement.Scalar),
    }),
) {
    static readonly User = Schema.Struct(Struct.Record(['username', 'fullName', 'homedir'], Schema.String));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceSnapshot };
