import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Waves = Program.field({
    params: { angle: 60, frequency: 6, sharpness: 5, speed: 0.1, warp: 0.6, grain: 1.3, layers: 1, fan: 0 },
    quality: 0.6,
    draw: (p, params) => {
        'use gpu';
        let crest = d.f32(0);
        let tint = d.f32(0);
        for (let layer = 0; layer < 8; layer += 1) {
            const at = d.f32(layer);
            const heading = std.radians(params.angle + at * params.fan);
            const swell = params.warp * Random.gradient(d.vec3f(p.mul(params.grain), at * 3.7 + Site.time() * params.speed * 0.5));
            const phase = std.dot(p, d.vec2f(std.cos(heading), std.sin(heading))) * params.frequency * (1 + at * 0.31) + swell - Site.time() * params.speed;
            const height = std.pow(0.5 + 0.5 * std.cos(Math.PI * 2 * phase), params.sharpness) * std.step(at + 0.5, params.layers);
            tint = std.select(tint, std.fract(phase * 0.5), height > crest);
            crest = std.max(crest, height);
        }
        return d.vec2f(crest, tint);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Waves };
