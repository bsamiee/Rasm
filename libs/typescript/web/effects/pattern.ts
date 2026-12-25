import { Array, Effect, Number, Schema } from 'effect';
import type { Html } from 'effect/ui/html';
import { SvgNode } from '#/svg-node';

// --- [TYPES] ---------------------------------------------------------------------------

const Length = Schema.Finite.check(Schema.isGreaterThan(0));

const Count = Schema.Int.check(Schema.isGreaterThan(0));

const Mark = Schema.TaggedUnion({
    Dot: { radius: Length },
    Star: { points: Schema.Int.check(Schema.isGreaterThan(2)), radius: Length, inner: Length.pipe(Schema.withConstructorDefault(Effect.succeed(1))), rotation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))) },
    Outline: { data: Schema.NonEmptyString, radius: Schema.optionalKey(Length) },
});

class Pattern extends Schema.Class<Pattern, { readonly brand: unique symbol }>('Pattern')({
    cell: Schema.Struct({ width: Length, height: Length }),
    mark: Mark,
    sites: Schema.NonEmptyArray(Schema.Tuple([Schema.Finite, Schema.Finite])).pipe(Schema.withConstructorDefault(Effect.succeed([[0, 0]] as const))),
    period: Schema.optionalKey(Schema.Struct({ columns: Count, rows: Count })),
    stroke: Schema.optionalKey(Schema.Struct({ width: Length, dashes: Schema.Finite.pipe(Schema.Array, Schema.optionalKey) })),
    rotation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    skew: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }).pipe(Schema.withConstructorDefault(Effect.succeed({ x: 0, y: 0 }))),
}) {
    static packed({ sides, radius, gap = 0, ...rest }: { readonly sides: 3 | 4 | 6; readonly radius: number; readonly gap?: number } & Omit<(typeof Pattern)['~type.make.in'], 'cell' | 'mark' | 'sites' | 'period'>): Pattern {
        const apothem = radius * Math.cos(Math.PI / sides);
        const step = radius * (1 + gap / (2 * apothem));
        const corner = (index: number, turn: number, [x, y]: readonly [number, number]) => {
            const bearing = (2 * Math.PI * index) / sides + turn;
            return `${Number.round(x + radius * Math.sin(bearing), 3)} ${Number.round(y - radius * Math.cos(bearing), 3)}`;
        };
        const shared = gap === 0 && rest.stroke !== undefined;
        const whole = (turn: number, from: readonly [number, number]) => `M${Array.makeBy(sides, (index) => corner(index, turn, from)).join('L')}z`;
        const forms = {
            3: { cell: { width: Math.sqrt(3) * step, height: 1.5 * step }, data: shared ? whole(0, [0, 0]) : `${whole(0, [0, 0])}${whole(Math.PI, [(Math.sqrt(3) * step) / 2, -step / 2])}`, brick: true, reach: 2 * step },
            4: { cell: { width: Math.SQRT2 * step, height: Math.SQRT2 * step }, data: shared ? `M${[0, 1, 2].map((index) => corner(index, -Math.PI / 4, [0, 0])).join('L')}` : whole(-Math.PI / 4, [0, 0]), brick: false, reach: radius },
            6: { cell: { width: Math.sqrt(3) * step, height: 1.5 * step }, data: shared ? `M${[0, 1, 2, 3].map((index) => corner(index, 0, [0, 0])).join('L')}` : whole(0, [0, 0]), brick: true, reach: radius },
        } as const;
        const { cell, data, brick, reach } = forms[sides];
        return Pattern.make({
            ...rest,
            cell,
            mark: { _tag: 'Outline', data, radius: reach },
            ...(brick && {
                sites: [
                    [0, 0],
                    [0.5, 1],
                ],
                period: { columns: 1, rows: 2 },
            }),
        });
    }

    tile() {
        const { cell, stroke, rotation, skew } = this;
        const across = (axis: 0 | 1) => 1 + Math.floor(this.sites.reduce((most, site) => Math.max(most, site[axis]), 0));
        const { columns, rows } = this.period ?? { columns: across(0), rows: across(1) };
        const size = { width: columns * cell.width, height: rows * cell.height };
        const { outline, reach } = Mark.match(this.mark, {
            Dot: ({ radius }) => ({ outline: `M${-radius} 0a${radius} ${radius} 0 1 0 ${radius * 2} 0a${radius} ${radius} 0 1 0 ${-radius * 2} 0z`, reach: radius }),
            Star: ({ points, radius, inner, rotation: start }) => {
                const radii = inner === 1 ? [radius] : [radius, radius * inner];
                const corners = Array.makeBy(points * radii.length, (index) => {
                    const bearing = ((start - 90 + (index * 360) / (points * radii.length)) * Math.PI) / 180;
                    return [Math.cos(bearing), Math.sin(bearing)].map((share) => Number.round(share * (radii[index % radii.length] ?? radius), 3)).join(' ');
                });
                return { outline: `M${corners.join('L')}z`, reach: Math.max(radius, radius * inner) };
            },
            Outline: ({ data, radius = Math.max(cell.width, cell.height) / 2 }) => ({ outline: data, reach: radius }),
        });
        const spill = reach + (stroke?.width ?? 0) * 2;
        const repeats = (center: number, length: number) => {
            const first = Math.floor((-spill - center) / length) + 1;
            return Array.makeBy(Math.ceil((length + spill - center) / length) - first, (period) => Number.round(center + (first + period) * length, 3));
        };
        const sites = this.sites.flatMap(([column, row]) => Array.cartesian(repeats((column + 0.5) * cell.width, size.width), repeats((row + 0.5) * cell.height, size.height)));
        return { ...size, rotation, skew, outline, sites, ...(stroke !== undefined && { stroke }) };
    }

    view<Msg>(h: Pick<Html.H<Msg>, 'el'>, id: string, paint: { readonly ink?: string; readonly ground?: string; readonly transform?: string } = {}) {
        return SvgNode.element(h, this.#node(id, paint));
    }

    toCss(): string {
        return SvgNode.image({}, this.#node('tile'), { name: 'rect', attributes: { width: '100%', height: '100%', fill: 'url(#tile)' } });
    }

    #node(id: string, { ink = '#000', ground, transform = '' }: { readonly ink?: string; readonly ground?: string; readonly transform?: string } = {}): SvgNode {
        const { width, height, rotation, skew, outline, sites, stroke } = this.tile();
        const drawn = stroke === undefined ? { fill: ink } : { fill: 'none', stroke: ink, 'stroke-width': stroke.width, 'stroke-dasharray': stroke.dashes?.join(' ') ?? 'none' };
        return {
            name: 'pattern',
            attributes: { id, width, height, patternUnits: 'userSpaceOnUse', patternTransform: `${transform} rotate(${rotation}) skewX(${skew.x}) skewY(${skew.y})` },
            children: [...(ground === undefined ? [] : [{ name: 'rect', attributes: { width, height, fill: ground } }]), ...sites.map(([x, y]) => ({ name: 'path', attributes: { ...drawn, d: outline, transform: `translate(${x} ${y})` } }))],
        };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pattern };
