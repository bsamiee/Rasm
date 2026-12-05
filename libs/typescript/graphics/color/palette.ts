import { Effect, Schema } from 'effect';
import { Color } from '#/color';

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Kind = Schema.Literals(['global', 'spot', 'process']);
const Value = Schema.TaggedUnion({
    Color: { color: Color },
    Cmyk: { c: Unit, m: Unit, y: Unit, k: Unit },
    Gray: { gray: Unit },
});

class Swatch extends Schema.Opaque<Swatch>()(
    Schema.Struct({
        name: Schema.String,
        value: Value,
        kind: Kind.pipe(Schema.withConstructorDefault(Effect.succeed('process' as const))),
    }),
) {}

class Group extends Schema.Opaque<Group>()(
    Schema.Struct({
        name: Schema.String,
        swatches: Schema.Array(Swatch),
    }),
) {}

class Palette extends Schema.Class<Palette, { readonly brand: unique symbol }>('Palette')({
    name: Schema.optionalKey(Schema.String),
    groups: Schema.Array(Group).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    swatches: Schema.Array(Swatch).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
}) {
    // --- [SCHEMAS]

    static readonly Kind = Kind;
    static readonly Value = Value;
    static readonly Swatch = Swatch;
    static readonly Group = Group;

    // --- [QUERIES]

    get allSwatches(): readonly Swatch[] {
        return [...this.swatches, ...this.groups.flatMap((group) => group.swatches)];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Palette };
