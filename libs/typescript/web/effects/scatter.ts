import { Array, Match, Predicate, Record, Schema, String, Struct } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Quantity } from '#/quantity';

// --- [TYPES] ---------------------------------------------------------------------------

const Spread = Schema.Union([Quantity, Schema.Struct({ least: Schema.Finite, most: Schema.Finite, step: Schema.optionalKey(Schema.Finite) }), Schema.Struct({ first: Schema.Finite, last: Schema.Finite })]);

const Parameters = Struct.Record(['x', 'y', 'size', 'heading', 'sweep', 'radius', 'travel', 'drag', 'gravity', 'rotation', 'spin', 'sway', 'tumble', 'birth', 'life', 'offset', 'cycles', 'hop', 'fadeIn', 'fadeOut', 'peak', 'shrink', 'swell', 'pull'], Schema.optionalKey(Spread));

// --- [OPERATIONS] ----------------------------------------------------------------------

const toCss = Match.fn((value: typeof Spread.Type, _name: string) => value).pipe(
    Match.when({ least: Predicate.isNumber }, ({ least, most, step }, _value, name) => `random(${name} element-scoped, ${[least, most, ...Array.fromNullishOr(step)].join(', ')})`),
    Match.when({ first: Predicate.isNumber }, ({ first, last }) => `(${first} + ${last - first} * (sibling-index() - 1) / sibling-count())`),
    Match.orElse(Quantity.toCss),
);

class Scatter extends Schema.Opaque<Scatter>()(Schema.Struct({ ...Decoration.fields, count: Schema.Int, ...Parameters })) {
    static view<Msg, Mark extends View.Children<Msg>[number]>(h: Pick<Html.Tags<Msg>, 'span'>, options: (typeof Scatter)['~type.make.in'], mark: (index: number) => Mark) {
        const scatter = Scatter.make(options, { disableChecks: true });
        const properties = Record.fromEntries(
            Struct.keys(Parameters).flatMap((key) => {
                const name = `--scatter-${String.kebabCase(key)}`;
                return Array.fromNullishOr(scatter[key]).map((value) => [name, toCss(value, name)] as const);
            }),
        );
        return Decoration.view(h, 'scatter', scatter, properties, Array.makeBy(scatter.count, mark));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scatter };
