import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rays = program({
    params: { origin: [-0.1, -0.12], angle: -50, spread: 46, softness: 0.7, density: 5, sharpness: 2.6, falloff: 0.7, speed: 0.1, haze: 0.12 },
    moves: ['speed'],
    quality: 0.6,
    field: (p, params) => {
        'use gpu';
        const from = p.sub(Domain.point(params.origin));
        const distance = std.length(from);
        const bearing = from.div(std.max(distance, 1e-4));
        const aim = std.radians(params.angle);
        const offAxisAngle = std.degrees(std.acos(std.clamp(std.dot(bearing, d.vec2f(std.cos(aim), std.sin(aim))), -1, 1)));
        const cone = 1 - std.smoothstep(params.spread * (1 - params.softness), params.spread, offAxisAngle);
        const slow = Random.gradientNoise(d.vec3f(bearing.mul(params.density), ShaderInputs.frame.$.time * params.speed));
        const quick = Random.gradientNoise(d.vec3f(bearing.mul(params.density * 2.3).add(9.1), -ShaderInputs.frame.$.time * params.speed * 1.7));
        const beam = std.pow(std.saturate(0.5 + 0.7 * slow + 0.4 * quick), params.sharpness);
        return d.vec2f(cone * std.exp(-distance * params.falloff) * std.mix(beam, 1, params.haze), 0.5 + 0.5 * slow);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rays };
