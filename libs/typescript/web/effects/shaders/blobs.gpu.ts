import { opSmoothUnion } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Blobs = program({
    params: { count: 1, radius: 0.28, variation: 0, orbit: 0, blend: 0.001, speed: 0.2, wobble: 0, glow: 0.45, fill: 0.9, rim: 1, light: 126, shade: 1 },
    moves: ['speed'],
    quality: 0.8,
    field: (p, params) => {
        'use gpu';
        let far = d.f32(8);
        for (let blob = 0; blob < d.i32(params.count); blob += 1) {
            const index = d.f32(blob);
            const chance = Random.hash(d.vec3f(index, 3, 7));
            const turn = index * 2.4 + ShaderInputs.frame.$.time * params.speed * std.mix(0.5, 1.2, chance.x);
            const center = d.vec2f(std.cos(turn), std.sin(turn * 1.3)).mul(params.orbit * std.mix(0.5, 1, chance.y));
            const off = std.length(p.sub(center)) - params.radius * (1 - params.variation * chance.z) + params.wobble * Random.gradientNoise(d.vec3f(p.mul(2.4), index + ShaderInputs.frame.$.time * params.speed));
            far = opSmoothUnion(far, off, std.max(params.blend, 1e-4));
        }
        const depth = std.saturate(-far / params.radius);
        const dome = std.sqrt(depth * (2 - depth));
        const sun = std.radians(params.light);
        const lit = std.mix(1, std.saturate(0.5 + 0.5 * std.dot(p.div(params.radius), d.vec2f(std.cos(sun), std.sin(sun))) + 0.35 * dome), params.shade);
        const edge = std.max(ShaderInputs.footprint(p), 1e-4);
        const inside = 1 - std.smoothstep(-edge, edge, far);
        return d.vec2f(inside * (params.fill * lit + params.rim * std.exp(-depth * 14)) + (1 - inside) * params.glow * std.exp((-std.max(far, 0) / params.radius) * 2.2), depth);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Blobs };
