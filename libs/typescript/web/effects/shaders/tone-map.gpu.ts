import { sdRoundedBox2d } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Site } from '#/shaders/site.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ordered = (site: d.v2f, order: number) => {
    'use gpu';
    let at = d.vec2i(site);
    let sum = d.i32(0);
    for (let bit = 0; bit < d.i32(order); bit += 1) {
        sum = sum * 4 + (((at.x & 1) ^ (at.y & 1)) * 2 + (at.y & 1));
        at = d.vec2i(at.x >> d.u32(1), at.y >> d.u32(1));
    }
    return (d.f32(sum) + 0.5) / std.exp2(order * 2);
};

const threshold = (screen: number, order: number, pixel: d.v2f, site: d.v2f, local: d.v2f) => {
    'use gpu';
    switch (d.i32(screen)) {
        case 1: {
            return ordered(site, order);
        }
        case 2: {
            return 0.5 - 0.25 * (std.cos(Math.PI * 2 * local.x) + std.cos(Math.PI * 2 * local.y));
        }
        case 3: {
            return 2 * std.abs(local.y);
        }
        default: {
            return Random.scramble(d.vec3f(std.floor(pixel), 5)).x;
        }
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ToneMap = {
    vertex: Stage.vertex(),
    screens: ['none', 'ordered', 'dot', 'line', 'noise'],
    ...Program.color({
        params: { size: 1, angle: 0, levels: 2, screen: 0, order: 3, gap: 0, roundness: 0, line: 0, gain: 1, bias: 0, knee: 0.85, halo: 0, spread: 3, grain: 0, opacity: 1 },
        draw: (_p, look) => {
            'use gpu';
            const pixel = Site.position.$;
            const size = std.max((look.size * Site.extent().x) / Site.box().x, 1);
            const grid = Site.rotate(pixel, look.angle).div(size);
            const site = std.floor(grid);
            const local = std.fract(grid).sub(0.5);
            const uv = Site.rotate(site.add(0.5).mul(size), -look.angle).div(Site.extent());
            const value = Site.previous(uv, 0);
            const halo = Site.previous(uv, look.spread).x + Site.previous(uv, look.spread + 2).x;
            const bright = value.x * look.gain + look.bias + halo * 0.5 * look.halo;
            const excess = std.max(bright - look.knee, 0);
            const lit = std.min(bright, look.knee) + excess / (1 + 4 * excess);
            const steps = std.saturate(lit + look.grain * (Random.scramble(d.vec3f(std.floor(pixel), 9)).y - 0.5)) * (look.levels - 1);
            const cut = threshold(look.screen, look.order, pixel, site, local);
            const soft = std.fwidth(cut);
            const over = std.select(std.smoothstep(cut - soft, cut + soft, std.fract(steps)), std.step(cut, std.fract(steps)), look.screen === 1);
            const level = std.select((std.floor(steps) + over) / (look.levels - 1), lit, look.screen === 0);
            const cell = std.select(1 - std.smoothstep(-0.5, 0.5, sdRoundedBox2d(local, d.vec2f(0.5 - look.gap * 0.5), look.roundness * 0.5) * size), 1, look.gap + look.roundness === 0);
            const step = std.abs(std.fract(lit * look.levels) - 0.5) / std.max(std.fwidth(lit * look.levels), 1e-5);
            const contour = std.select(1 - std.smoothstep(look.line * 0.5 - 0.5, look.line * 0.5 + 0.5, step), 1, look.line === 0);
            return Site.shade(level, value.y).mul(cell * contour * look.opacity);
        },
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToneMap };
