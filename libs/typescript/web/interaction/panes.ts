import { Array, Number, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Layout = Schema.Struct({ panes: Schema.Array(Schema.Struct({ minimum: Schema.Finite, maximum: Schema.Finite, collapsedSize: Schema.optionalKey(Schema.Finite) })), sizes: Schema.Array(Schema.Finite) }).check(Schema.makeFilter(({ panes, sizes }) => panes.length === sizes.length || 'one size for each pane'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const distribute = ({ panes, sizes }: typeof Layout.Type, order: readonly number[], amount: number) =>
    Array.reduce(order, { absorbed: 0, sizes }, (total, index) => {
        const { minimum = 0, maximum = 0, collapsedSize = minimum } = panes[index] ?? {};
        const size = total.sizes[index] ?? 0;
        const targetSize = size - (amount - total.absorbed);
        const next = targetSize < (minimum + collapsedSize) / 2 ? collapsedSize : Number.clamp(targetSize, { minimum, maximum });
        return { absorbed: total.absorbed + size - next, sizes: total.sizes.with(index, next) };
    });

class Panes extends Schema.Class<Panes, { readonly Panes: unique symbol }>('Panes')(Layout) {
    resize(separator: number, delta: number): Panes {
        const { panes, sizes } = this;
        const before = Array.makeBy(separator + 1, (index) => separator - index);
        const after = Array.range(separator + 1, sizes.length - 1);
        const [growing, shrinking] = delta > 0 ? [before, after] : [after, before];
        const available = distribute(this, growing, -Math.abs(delta)).absorbed;
        const shrunk = distribute(this, shrinking, -available);
        const grown = distribute({ panes, sizes: shrunk.sizes }, growing, -shrunk.absorbed);
        const tolerance = globalThis.Number.EPSILON * sizes.length * Number.sumAll(sizes);
        return Math.abs(grown.absorbed + shrunk.absorbed) <= tolerance ? Panes.make({ panes, sizes: grown.sizes }) : this;
    }

    step(separator: number, delta: number): Panes {
        const collapseDeltas = this.panes.slice(separator, separator + 2).flatMap(({ minimum, collapsedSize = minimum }) => (minimum === collapsedSize ? [] : [Math.sign(delta) * (minimum - collapsedSize)]));
        const resized = [delta, ...collapseDeltas].map((amount) => this.resize(separator, amount)).find(({ sizes }) => sizes[separator] !== this.sizes[separator]);
        return resized ?? this;
    }

    limits(separator: number): { readonly minimum: number; readonly maximum: number } {
        const sizeAfter = (delta: number) => this.resize(separator, delta).sizes[separator] ?? 0;
        return { minimum: sizeAfter(-Infinity), maximum: sizeAfter(Infinity) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Panes };
