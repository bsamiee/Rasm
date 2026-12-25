import { linearRgbToOklab, linearToSrgb, oklabToLinearRgb, srgbToLinear } from '@typegpu/color';
import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Records } from '#/shaders/records.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const points = Records.of({ at: [0, 0], drift: [0, 0], weight: 1 });

const seat = (point: number, speed: number) => {
    'use gpu';
    const turn = Site.time() * speed + d.f32(point) * 2.4;
    return points
        .read('at')(point)
        .add(
            points
                .read('drift')(point)
                .mul(d.vec2f(std.sin(turn), std.cos(turn))),
        );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ColorPoints = Program.color({
    params: { falloff: 6, speed: 0.4, warp: 0, warpScale: 1.4, grain: 1 },
    record: points.each,
    quality: 0.5,
    draw: (p, params) => {
        'use gpu';
        const slow = Site.time() * params.speed * 0.3;
        const bent = p.add(d.vec2f(Random.gradient(d.vec3f(p.mul(params.warpScale), slow)), Random.gradient(d.vec3f(p.mul(params.warpScale), slow + 9.7))).mul(params.warp));
        let nearest = d.f32(1e4);
        for (let point = 0; point < d.i32(Site.count()); point += 1) {
            const off = bent.sub(seat(point, params.speed));
            nearest = std.min(nearest, std.dot(off, off));
        }
        let sum = d.vec4f();
        let mass = d.f32(0);
        for (let point = 0; point < d.i32(Site.count()); point += 1) {
            const off = bent.sub(seat(point, params.speed));
            const color = Site.shade(d.f32(point) / std.max(Site.count() - 1, 1), 0);
            const weight = points.read('weight')(point).x * std.exp((nearest - std.dot(off, off)) * params.falloff);
            sum = sum.add(d.vec4f(linearRgbToOklab(srgbToLinear(color.rgb.div(std.max(color.a, 1e-4)))), 1).mul(color.a * weight));
            mass += weight;
        }
        const color = linearToSrgb(std.saturate(oklabToLinearRgb(sum.xyz.div(std.max(sum.w, 1e-4)))));
        const alpha = sum.w / std.max(mass, 1e-4);
        const dither = ((Random.scramble(d.vec3f(std.floor(Site.position.$), 1)).x - 0.5) * params.grain) / 255;
        return d.vec4f(std.saturate(color.add(dither)).mul(alpha), alpha);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorPoints };
