import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ridges = program({
    params: { count: 5, horizon: 0.16, spacing: 0.14, amplitude: 0.3, frequency: 1.6, octaves: 4, crease: 0.3, drift: 0.02, haze: 0.75, sky: 1, rim: 0.25, sheen: 0.03 },
    moves: ['drift'],
    field: (p, params) => {
        'use gpu';
        let light = params.sky;
        let tint = d.f32(0);
        const edge = std.max(ShaderInputs.footprint(p), 1e-4);
        for (let ridge = 0; ridge < d.i32(params.count); ridge += 1) {
            const index = d.f32(ridge);
            const nearness = (index + 1) / params.count;
            const crest = params.horizon - index * params.spacing + params.amplitude * (Random.fractalNoise(d.vec3f((p.x + ShaderInputs.frame.$.time * params.drift * (index + 1)) * params.frequency, index * 9.7, 0), params.octaves, 0.5, 2, params.crease) - 0.5);
            const depth = crest - p.y;
            const coverage = std.smoothstep(-edge, edge, depth);
            light = std.mix(light, params.haze * (1 - nearness) + params.rim * std.exp(-std.max(depth, 0) / std.max(params.sheen, 1e-4)), coverage);
            tint = std.mix(tint, nearness, coverage);
        }
        return d.vec2f(light, tint);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ridges };
