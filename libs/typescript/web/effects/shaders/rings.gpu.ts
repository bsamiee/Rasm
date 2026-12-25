import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rings = Program.field({
    params: { radius: 0.12, spacing: 0.09, count: 5, width: 0.002, glow: 0.12, speed: 0.4, falloff: 2.4, wobble: 0, sweep: 0, spin: 0, disc: 0 },
    draw: (p, params) => {
        'use gpu';
        const far = std.length(p);
        const bearing = p.div(std.max(far, 1e-4));
        const reach = far * (1 + params.wobble * Random.gradient(d.vec3f(bearing.mul(1.6), Site.time() * 0.3)));
        const growth = std.fract(Site.time() * params.speed);
        const order = (reach - params.radius) / params.spacing - growth;
        const near = std.clamp(std.round(order), -1, params.count - 1);
        const off = std.abs(order - near) * params.spacing;
        const width = std.max(params.width, Site.footprint(p) * 0.75);
        const line = std.exp(-(off * off) / (width * width)) + params.glow * std.exp(-off / (width * 6));
        const age = (near + growth + 1) / (params.count + 1);
        const lag = std.fract((std.select(-1, 1, bearing.y > 0) * std.acos(std.clamp(bearing.x, -1, 1))) / (Math.PI * 2) + Site.time() * params.spin);
        const disc = params.disc * (1 - std.smoothstep(params.radius * 0.97, params.radius * 1.03, reach));
        return d.vec2f(std.max(line * std.mix(1, std.pow(lag, 6), params.sweep) * std.exp(-age * params.falloff), disc), age);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rings };
