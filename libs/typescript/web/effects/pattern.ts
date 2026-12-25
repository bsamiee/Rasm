import { Array, Effect, Number, Schema } from 'effect';
import { svgImage } from '#/svg-image';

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
}) {
    tile() {
        const { cell, stroke, rotation } = this;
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
        return { ...size, rotation, outline, sites, ...(stroke !== undefined && { stroke }) };
    }

    toCss(): string {
        const { width, height, rotation, outline, sites, stroke } = this.tile();
        const ink = stroke === undefined ? {} : { fill: 'none', stroke: '#000', 'stroke-width': stroke.width, 'stroke-dasharray': stroke.dashes?.join(' ') ?? 'none' };
        return svgImage({}, [
            { name: 'defs', attributes: {}, children: [{ name: 'path', attributes: { id: 'mark', d: outline, ...ink } }] },
            { name: 'pattern', attributes: { id: 'tile', width, height, patternUnits: 'userSpaceOnUse', patternTransform: `rotate(${rotation})` }, children: sites.map(([x, y]) => ({ name: 'use', attributes: { href: '#mark', x, y } })) },
            { name: 'rect', attributes: { width: '100%', height: '100%', fill: 'url(#tile)' } },
        ]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pattern };
