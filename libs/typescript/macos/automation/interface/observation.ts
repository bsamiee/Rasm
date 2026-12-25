import { Schema, Struct } from 'effect';
import { Element } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

interface OptionFromOptionalKey extends Struct.Lambda {
    <S extends Schema.Constraint>(self: S): Schema.OptionFromOptionalKey<S>;
    readonly '~lambda.out': this['~lambda.in'] extends Schema.Constraint ? Schema.OptionFromOptionalKey<this['~lambda.in']> : never;
}

const { container, control } = Element.cases;
const optional = Struct.lambda<OptionFromOptionalKey>(Schema.OptionFromOptionalKey);
const Condition = Schema.TaggedUnion({ value: { at: Element.Locator, value: Element.Value }, documents: { held: Schema.Boolean }, modal: { at: Schema.optionalKey(Element.Locator) } });
const Control = Schema.Struct({ ...Struct.pick(control.fields, ['kind', 'positional']), role: Schema.String, ...Struct.map(Element.Description.fields, optional), options: Schema.String.pipe(Schema.Array, optional), ...Struct.Record(['opens', 'alternate', 'parent'], optional(Element.Locator)) });
class InterfaceObservation extends Schema.Opaque<InterfaceObservation>()(
    Schema.Struct({
        build: optional(Schema.String),
        container: Element.Locator,
        ...Struct.pick(container.fields, ['kind', 'modal', 'truncated']),
        title: optional(Schema.String),
        layer: optional(Schema.Int),
        size: optional(Element.Point),
        ...Struct.Record(['default', 'cancel', 'close'], optional(Element.Locator)),
        opened: Schema.DateTimeUtcFromString,
        at: Schema.DateTimeUtcFromString,
        opener: optional(Schema.Struct({ container: Element.Locator, control: Element.Locator })),
        documents: Schema.Array(Schema.String),
        conditions: Schema.Array(Condition),
        controls: Schema.Record(Element.Locator, Control),
        layout: Schema.Record(Element.Locator, Element.Frame),
        values: Schema.Record(Element.Locator, Element.Value),
    }),
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceObservation };
