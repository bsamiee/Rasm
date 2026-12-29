import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Threads = program({
    params: { count: 18, spread: 0.7, taper: 0.8, amplitude: 0.22, frequency: 1.4, phase: 3, speed: 0.12, width: 0.0022, halo: 0.16, reach: 4 },
    moves: ['speed'],
    field: (p, params) => {
        'use gpu';
        let light = d.f32(0);
        let tint = d.f32(0);
        const pinch = std.mix(1, std.smoothstep(0, 0.8, std.abs(p.x)), params.taper);
        const line = ShaderInputs.hairline(params.width, ShaderInputs.footprint(p));
        for (let strand = 0; strand < d.i32(params.count); strand += 1) {
            const share = (d.f32(strand) + 0.5) / params.count;
            const height = (share - 0.5) * params.spread * pinch + params.amplitude * Random.gradientNoise(d.vec3f(p.x * params.frequency, share * params.phase, ShaderInputs.frame.$.time * params.speed));
            const above = p.y - height;
            const slope = d.vec2f(std.dpdx(above), std.dpdy(above));
            const distance = (std.abs(above) * ShaderInputs.footprint(p)) / (std.max(std.length(slope), 1e-6) * line.x);
            const glow = (std.exp(-distance * distance) + params.halo / (1 + (distance * distance) / (params.reach * params.reach))) * line.y;
            tint = std.select(tint, share, glow > light);
            light = std.max(light, glow) + std.min(light, glow) * 0.35;
        }
        return d.vec2f(light, tint);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Threads };
