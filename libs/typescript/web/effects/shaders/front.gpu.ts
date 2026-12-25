import { d, std } from 'typegpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Front = {
    order: (uv: d.v2f, from: d.v2f, direction: d.v2f, chance: number, scatter: number) => {
        'use gpu';
        const farthest = std.length(std.max(from, d.vec2f(1).sub(from)));
        const radial = std.length(uv.sub(from)) / farthest;
        const span = std.max(std.abs(direction.x) + std.abs(direction.y), 1e-4);
        const linear = std.dot(uv.sub(0.5), direction) / span + 0.5;
        return std.mix(std.select(radial, linear, std.dot(direction, direction) > 0), chance, scatter);
    },
    coverage: (order: number, share: number, width: number) => {
        'use gpu';
        const edge = share * (1 + width);
        return std.smoothstep(order, order + std.max(width, 1e-4), edge);
    },
    crest: (order: number, share: number, width: number, trail: number) => {
        'use gpu';
        const past = share * (1 + width) - order - width * 0.5;
        return std.exp(-std.abs(past) / std.max(std.select(width, trail, past > 0), 1e-4)) * std.step(1e-4, share) * std.step(share, 1 - 1e-4);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Front };
