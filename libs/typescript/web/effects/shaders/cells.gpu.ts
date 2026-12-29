import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Cells = program({
    params: { jitter: 1, speed: 0.12, body: 1, sharpness: 1.4, variation: 0.6, lines: 0, edge: 0.05 },
    moves: ['speed'],
    domain: { scale: 5 },
    quality: 0.8,
    field: (p, params) => {
        'use gpu';
        const cell = std.floor(p);
        let near = d.f32(8);
        let next = d.f32(8);
        let tint = d.f32(0);
        for (let neighbor = 0; neighbor < 9; neighbor += 1) {
            const index = d.f32(neighbor);
            const site = cell.add(d.vec2f(index - std.floor(index / 3) * 3 - 1, std.floor(index / 3) - 1));
            const chance = Random.hash(d.vec3f(site, 3));
            const turn = Math.PI * 2 * (chance.xy.x + ShaderInputs.frame.$.time * params.speed * (0.5 + chance.z));
            const seat = d.vec2f(0.5 + 0.5 * params.jitter * std.cos(turn) * chance.y, 0.5 + 0.5 * params.jitter * std.sin(turn) * chance.z);
            const off = std.length(site.add(seat).sub(p));
            next = std.min(next, std.max(near, off));
            tint = std.select(tint, chance.z, off < near);
            near = std.min(near, off);
        }
        const body = params.body * std.pow(std.saturate(1 - near), params.sharpness) * std.mix(1, tint, params.variation);
        const line = params.lines * (1 - std.smoothstep(params.edge, params.edge + ShaderInputs.footprint(p) * 1.5, next - near));
        return d.vec2f(std.max(body, line), tint);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cells };
