import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nearest = (p: d.v2f, sides: number) => {
    'use gpu';
    if (sides > 5) {
        const pitch = d.vec2f(1, Math.sqrt(3));
        const even = std.fract(p.div(pitch)).sub(0.5).mul(pitch);
        const odd = std.fract(p.div(pitch).add(0.5)).sub(0.5).mul(pitch);
        const local = std.select(odd, even, std.dot(even, even) < std.dot(odd, odd));
        const center = p.sub(local);
        return d.vec4f(local, std.round(center.x * 2), std.round((center.y * 2) / Math.sqrt(3)));
    }
    if (sides > 3) {
        return d.vec4f(std.fract(p).sub(0.5), std.floor(p));
    }
    const skew = d.vec2f(p.x - p.y / Math.sqrt(3), (p.y * 2) / Math.sqrt(3));
    const cell = std.floor(skew);
    const inner = std.fract(skew);
    const turned = std.step(1, inner.x + inner.y);
    const middle = cell.add((1 + turned) / 3);
    const local = p.sub(d.vec2f(middle.x + middle.y * 0.5, (middle.y * Math.sqrt(3)) / 2));
    return d.vec4f(local.x, std.mix(local.y, -local.y, turned), cell.x * 2 + turned, cell.y);
};

const inset = (local: d.v2f, sides: number) => {
    'use gpu';
    const start = std.select(0, -90, sides < 4);
    let reach = d.f32(-1);
    for (let side = 0; side < 6; side += 1) {
        const turn = std.radians(start + (d.f32(side) * 360) / sides);
        reach = std.max(reach, std.select(-1, std.dot(local, d.vec2f(std.cos(turn), std.sin(turn))), d.f32(side) < sides));
    }
    return std.select(0.5, 1 / Math.sqrt(12), sides < 4) - reach;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Lattice = program({
    params: { sides: 4, dots: 0, tiles: 1, lines: 0, size: 0.6, softness: 0.02, jitter: 0, density: 1, flicker: 0, rate: 0, layers: 1, depth: 0, velocity: [0, 0], pulse: 0 },
    moves: ['velocity', 'rate', 'pulse'],
    domain: { scale: 9 },
    field: (p, params) => {
        'use gpu';
        let light = d.f32(0);
        let tint = d.f32(0);
        const footprint = ShaderInputs.footprint(p);
        for (let layer = 0; layer < d.i32(params.layers); layer += 1) {
            const index = d.f32(layer);
            const spread = 1 + index * params.depth;
            const site = nearest(
                p
                    .sub(params.velocity.mul(ShaderInputs.frame.$.time / spread))
                    .mul(spread)
                    .add(index * 17.3),
                params.sides,
            );
            const chance = Random.hash(d.vec3f(site.zw, index));
            const beat = ShaderInputs.frame.$.time * params.rate + chance.z * 7;
            const currentLevel = Random.hash(d.vec3f(site.zw, std.floor(beat) + 31)).x;
            const next = Random.hash(d.vec3f(site.zw, std.floor(beat) + 32)).x;
            const level = std.mix(1, std.mix(currentLevel, next, std.smoothstep(0, 1, std.fract(beat))), params.flicker);
            const edge = std.max(params.softness * params.size, footprint * spread);
            const wave = std.mix(1, 0.5 + 0.5 * std.cos(std.length(site.zw) * 0.6 - ShaderInputs.frame.$.time * 4), params.pulse);
            const off = std.length(site.xy.sub(chance.xy.sub(0.5).mul(params.jitter * (1 - params.size))));
            const border = inset(site.xy, params.sides);
            const dot = params.dots * (1 - std.smoothstep(params.size * 0.5 - edge, params.size * 0.5 + edge, off));
            const tile = params.tiles * std.smoothstep((1 - params.size) * 0.5 - edge, (1 - params.size) * 0.5 + edge, border);
            const line = std.clamp((params.lines * 0.5 - border) / edge + 0.5, 0, std.min(1, params.lines / edge));
            const inner = std.select(0.5, 1 / Math.sqrt(12), params.sides < 4);
            const area = std.select(std.select(1, Math.sqrt(3) / 2, params.sides > 5), Math.sqrt(3) / 4, params.sides < 4);
            const tiled = std.saturate(1 - (1 - params.size) / (2 * inner));
            const lined = std.saturate(1 - params.lines / (2 * inner));
            const mean = std.max(std.max((params.dots * Math.PI * params.size * params.size) / (4 * area), params.tiles * tiled * tiled), 1 - lined * lined);
            const crowded = std.saturate(footprint * spread);
            const share = (std.mix(std.max(std.max(dot, tile), line), mean, crowded * crowded) * level * wave * std.step(1 - params.density, chance.x)) / std.sqrt(spread);
            tint = std.select(tint, chance.y, share > light);
            light = std.max(light, share);
        }
        return d.vec2f(light, tint);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lattice };
