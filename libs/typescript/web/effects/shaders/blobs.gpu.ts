import { opSmoothUnion } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Blobs = Program.field({
    params: { count: 1, radius: 0.28, variation: 0, orbit: 0, blend: 0.001, speed: 0.2, wobble: 0, glow: 0.45, fill: 0.9, rim: 1, light: 126, shade: 1 },
    moves: ['speed'],
    quality: 0.8,
    draw: (p, params) => {
        'use gpu';
        let far = d.f32(8);
        for (let blob = 0; blob < d.i32(params.count); blob += 1) {
            const at = d.f32(blob);
            const chance = Random.scramble(d.vec3f(at, 3, 7));
            const turn = at * 2.4 + Site.time() * params.speed * std.mix(0.5, 1.2, chance.x);
            const center = d.vec2f(std.cos(turn), std.sin(turn * 1.3)).mul(params.orbit * std.mix(0.5, 1, chance.y));
            const off = std.length(p.sub(center)) - params.radius * (1 - params.variation * chance.z) + params.wobble * Random.gradient(d.vec3f(p.mul(2.4), at + Site.time() * params.speed));
            far = opSmoothUnion(far, off, std.max(params.blend, 1e-4));
        }
        const depth = std.saturate(-far / params.radius);
        const dome = std.sqrt(depth * (2 - depth));
        const sun = std.radians(params.light);
        const lit = std.mix(1, std.saturate(0.5 + 0.5 * std.dot(p.div(params.radius), d.vec2f(std.cos(sun), std.sin(sun))) + 0.35 * dome), params.shade);
        const edge = std.max(Site.footprint(p), 1e-4);
        const inside = 1 - std.smoothstep(-edge, edge, far);
        return d.vec2f(inside * (params.fill * lit + params.rim * std.exp(-depth * 14)) + (1 - inside) * params.glow * std.exp((-std.max(far, 0) / params.radius) * 2.2), depth);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Blobs };
