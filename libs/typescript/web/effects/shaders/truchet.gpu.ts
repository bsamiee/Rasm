import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Truchet = program({
    params: { width: 0.12, softness: 0.01, bands: 1, seed: 0, flow: 0.6, beads: 1, contrast: 0.6 },
    moves: ['flow'],
    domain: { scale: 7 },
    field: (p, params) => {
        'use gpu';
        const cell = std.floor(p);
        const chance = Random.hash(d.vec3f(cell, params.seed));
        const local = std.fract(p);
        const mirroredPoint = d.vec2f(std.select(local.x, 1 - local.x, chance.x > 0.5), local.y);
        const corner = std.select(d.vec2f(0, 0), d.vec2f(1, 1), mirroredPoint.x + mirroredPoint.y > 1);
        const from = mirroredPoint.sub(corner);
        const distance = std.abs(std.fract((std.length(from) - 0.5) * params.bands + 0.5) - 0.5) / params.bands;
        const edge = std.max(params.softness, ShaderInputs.footprint(p));
        const line = 1 - std.smoothstep(params.width * 0.5 - edge, params.width * 0.5 + edge, distance);
        const parity = std.select(-1, 1, std.fract((cell.x + cell.y) * 0.5) > 0.25);
        const arcPosition = (std.atan(std.abs(from.y) / std.max(std.abs(from.x), 1e-5)) / (Math.PI * 0.5)) * parity;
        const bead = 0.5 + 0.5 * std.cos(Math.PI * 2 * (arcPosition * params.beads - ShaderInputs.frame.$.time * params.flow));
        return d.vec2f(line * std.mix(1, bead, params.contrast), chance.y);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Truchet };
