import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Waves = program({
    params: { angle: 60, frequency: 6, sharpness: 5, speed: 0.1, layers: 1, fan: 0 },
    moves: ['speed'],
    domain: { warp: 0.1, warpScale: 1.3, warpSpeed: 0.05 },
    quality: 0.6,
    field: (p, params) => {
        'use gpu';
        let crest = d.f32(0);
        let tint = d.f32(0);
        for (let layer = 0; layer < d.i32(params.layers); layer += 1) {
            const index = d.f32(layer);
            const heading = std.radians(params.angle + index * params.fan);
            const phase = std.dot(p, d.vec2f(std.cos(heading), std.sin(heading))) * params.frequency * (1 + index * 0.31) + index * 0.37 - ShaderInputs.frame.$.time * params.speed;
            const height = std.pow(0.5 + 0.5 * std.cos(Math.PI * 2 * phase), params.sharpness);
            tint = std.select(tint, std.fract(phase * 0.5), height > crest);
            crest = std.max(crest, height);
        }
        return d.vec2f(crest, tint);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Waves };
