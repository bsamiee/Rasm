import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Dissolve = Program.color({
    params: { progress: 0, softness: 0.06, octaves: 4, sweep: [0, 0], burn: 0.7, burnWidth: 0.05 },
    domain: { scale: 5 },
    draw: (p, params) => {
        'use gpu';
        const uv = Site.uv(d.vec2f());
        const course = std.dot(uv.sub(0.5), params.sweep) + 0.5;
        const order = std.saturate(std.mix(Random.fractal(d.vec3f(p, 0), params.octaves, 0.5, 2, 0), course, std.saturate(std.length(params.sweep)) * 0.7));
        const front = params.progress * (1 + params.softness);
        const shown = std.smoothstep(order, order + params.softness, front);
        const edge = params.burn * std.exp(-std.abs(front - order - params.softness * 0.5) / params.burnWidth) * std.saturate(params.progress * 8) * std.saturate((1 - params.progress) * 8);
        const mixed = std.mix(Site.pictures[0](uv, 0), Site.pictures[1](uv, 0), shown);
        const light = Site.shade(shown, 0).mul(edge);
        return mixed.mul(1 - light.a).add(light);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dissolve };
