import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Aurora = program({
    params: { altitude: -0.12, height: 0.2, hem: 0.018, folds: 1.7, sway: 0.16, rays: 9, streak: 0.8, speed: 0.1, layers: 3, spacing: 0.07, attenuation: 0.6 },
    moves: ['speed'],
    quality: 0.6,
    field: (p, params) => {
        'use gpu';
        let light = d.f32(0);
        let rise = d.f32(0);
        for (let layer = 0; layer < d.i32(params.layers); layer += 1) {
            const index = d.f32(layer);
            const fold = Random.gradientNoise(d.vec3f(p.x * params.folds, index * 5.3, ShaderInputs.frame.$.time * params.speed));
            const above = p.y - (params.altitude + index * params.spacing + params.sway * fold);
            const body = std.exp(std.select(above / params.hem, -above / params.height, above > 0));
            const ray = std.saturate(0.5 + 0.9 * Random.gradientNoise(d.vec3f((p.x + fold * params.sway) * params.rays, p.y * 0.8 + index * 2.1, ShaderInputs.frame.$.time * params.speed * 2)));
            const share = std.pow(params.attenuation, index) * body * std.mix(1, ray, params.streak);
            light += share;
            rise += share * std.saturate(above / (params.height * 2));
        }
        return d.vec2f(light, rise / std.max(light, 1e-4));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Aurora };
