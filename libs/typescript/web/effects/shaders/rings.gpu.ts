import { d, std } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rings = program({
    params: { radius: 0.12, spacing: 0.09, count: 5, width: 0.002, glow: 0.12, speed: 0.4, falloff: 2.4, wobble: 0, sweep: 0, spin: 0, disc: 0 },
    moves: ['speed', 'spin', 'wobble'],
    field: (p, params) => {
        'use gpu';
        const distance = std.length(p);
        const bearing = p.div(std.max(distance, 1e-4));
        const reach = distance * (1 + params.wobble * Random.gradientNoise(d.vec3f(bearing.mul(1.6), ShaderInputs.frame.$.time * 0.3)));
        const growth = std.fract(ShaderInputs.frame.$.time * params.speed);
        const order = (reach - params.radius) / params.spacing - growth;
        const near = std.clamp(std.round(order), -1, params.count - 1);
        const off = std.abs(order - near) * params.spacing;
        const width = ShaderInputs.hairline(params.width, ShaderInputs.footprint(p));
        const line = (std.exp(-(off * off) / (width.x * width.x)) + params.glow * std.exp(-off / (width.x * 6))) * width.y;
        const age = (near + growth + 1) / (params.count + 1);
        const lag = std.fract(ShaderInputs.bearing(p) + ShaderInputs.frame.$.time * params.spin);
        const disc = params.disc * (1 - std.smoothstep(params.radius * 0.97, params.radius * 1.03, reach));
        return d.vec2f(std.max(line * std.mix(1, std.pow(lag, 6), params.sweep) * std.exp(-age * params.falloff), disc), age);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rings };
