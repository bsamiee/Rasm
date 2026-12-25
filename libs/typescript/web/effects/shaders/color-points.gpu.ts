import { linearRgbToOklab, oklabToLinearRgb } from '@typegpu/color';
import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { Program } from '#/shaders/program.gpu';
import { Records } from '#/shaders/records.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const points = Records.of({ at: [0.5, 0.5], drift: [0, 0], weight: 1 });

const seat = (point: number, speed: number) => {
    'use gpu';
    const turn = Site.time() * speed + d.f32(point) * 2.4;
    const drift = points.read('drift')(point);
    return Domain.point(points.read('at')(point)).add(drift.mul(d.vec2f(std.sin(turn), std.cos(turn))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ColorPoints = Program.color({
    params: { falloff: 6, speed: 0.4 },
    moves: ['speed'],
    record: points.each,
    quality: 0.5,
    draw: (p, params) => {
        'use gpu';
        let nearest = d.f32(1e4);
        let sum = d.vec4f();
        let mass = d.f32(0);
        for (let point = 0; point < d.i32(Site.count()); point += 1) {
            const off = p.sub(seat(point, params.speed));
            const far = std.dot(off, off);
            const closest = std.min(nearest, far);
            const color = Site.linear(Site.shade(d.f32(point) / std.max(Site.count() - 1, 1), 0));
            const kept = std.exp((closest - nearest) * params.falloff);
            const weight = points.read('weight')(point).x * std.exp((closest - far) * params.falloff);
            sum = sum.mul(kept).add(d.vec4f(linearRgbToOklab(color.rgb.div(std.max(color.a, 1e-4))), 1).mul(color.a * weight));
            mass = mass * kept + weight;
            nearest = closest;
        }
        const alpha = sum.w / std.max(mass, 1e-4);
        return d.vec4f(std.saturate(oklabToLinearRgb(sum.xyz.div(std.max(sum.w, 1e-4)))).mul(alpha), alpha);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorPoints };
