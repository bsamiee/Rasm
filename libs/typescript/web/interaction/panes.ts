import { Array, Number, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Pane = Schema.Struct({ minimum: Schema.Finite, maximum: Schema.Finite, collapsed: Schema.optionalKey(Schema.Finite) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const fit = (size: number, { minimum, maximum, collapsed }: typeof Pane.Type): number => (collapsed !== undefined && size < (minimum + collapsed) / 2 ? collapsed : Number.clamp(size, { minimum, maximum }));

const draw = (sizes: readonly number[], panes: readonly (typeof Pane.Type)[], order: readonly number[], amount: number) =>
    Array.reduce(order, { taken: 0, sizes }, (held, index) =>
        Option.match(Option.all([Array.get(held.sizes, index), Array.get(panes, index)]), {
            onNone: () => held,
            onSome: ([size, pane]) => {
                const next = fit(size - (amount - held.taken), pane);
                return { taken: held.taken + size - next, sizes: held.sizes.with(index, next) };
            },
        }),
    );

const Panes = {
    Pane,
    resize: (sizes: readonly number[], panes: readonly (typeof Pane.Type)[], separator: number, delta: number): readonly number[] => {
        const before = Array.makeBy(separator + 1, (index) => separator - index);
        const after = Array.makeBy(sizes.length - separator - 1, (index) => separator + 1 + index);
        const [growing, shrinking] = delta > 0 ? [before, after] : [after, before];
        const room = draw(sizes, panes, growing, -Math.abs(delta)).taken;
        const shrunk = draw(sizes, panes, shrinking, -room);
        const grown = draw(shrunk.sizes, panes, growing, -shrunk.taken);
        return Math.abs(grown.taken + shrunk.taken) < 1e-6 ? grown.sizes : sizes;
    },
    step: (sizes: readonly number[], panes: readonly (typeof Pane.Type)[], separator: number, delta: number): readonly number[] => {
        const moved = Panes.resize(sizes, panes, separator, delta);
        const { minimum = 0, collapsed = minimum } = panes[separator] ?? {};
        return moved[separator] === sizes[separator] && minimum !== collapsed ? Panes.resize(sizes, panes, separator, Math.sign(delta) * (minimum - collapsed)) : moved;
    },
    limits: (sizes: readonly number[], panes: readonly (typeof Pane.Type)[], separator: number) => {
        const reach = (delta: number) => Panes.resize(sizes, panes, separator, delta)[separator] ?? 0;
        return { minimum: reach(-Infinity), maximum: reach(Infinity) };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Panes };
