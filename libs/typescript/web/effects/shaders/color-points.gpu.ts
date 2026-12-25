import { linearRgbToOklab, oklabToLinearRgb } from '@typegpu/color';
import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Program } from '#/shaders/program.gpu';
import { Records } from '#/shaders/records.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const points = Records.of({ position: [0.5, 0.5], drift: [0, 0], weight: 1 });

const positionOf = (point: number, speed: number) => {
    'use gpu';
    const turn = ShaderInputs.time() * speed + d.f32(point) * 2.4;
    const drift = points.read('drift')(point);
    return Domain.point(points.read('position')(point)).add(drift.mul(d.vec2f(std.sin(turn), std.cos(turn))));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ColorPoints = Program.color({
    params: { falloff: 6, speed: 0.4 },
    moves: ['speed'],
    record: points.defaults,
    quality: 0.5,
    draw: (p, params) => {
        'use gpu';
        let nearest = d.f32(1e4);
        let sum = d.vec4f();
        let mass = d.f32(0);
        for (let point = 0; point < d.i32(ShaderInputs.recordCount()); point += 1) {
            const off = p.sub(positionOf(point, params.speed));
            const far = std.dot(off, off);
            const closest = std.min(nearest, far);
            const color = ShaderInputs.linear(ShaderInputs.rampColor(d.f32(point) / std.max(ShaderInputs.recordCount() - 1, 1), 0));
            const previousWeight = std.exp((closest - nearest) * params.falloff);
            const weight = points.read('weight')(point).x * std.exp((closest - far) * params.falloff);
            sum = sum.mul(previousWeight).add(d.vec4f(linearRgbToOklab(color.rgb.div(std.max(color.a, 1e-4))), 1).mul(color.a * weight));
            mass = mass * previousWeight + weight;
            nearest = closest;
        }
        const alpha = sum.w / std.max(mass, 1e-4);
        return d.vec4f(std.saturate(oklabToLinearRgb(sum.xyz.div(std.max(sum.w, 1e-4)))).mul(alpha), alpha);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorPoints };
