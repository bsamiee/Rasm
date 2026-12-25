import { linearToSrgb } from '@typegpu/color';
import { sdRoundedBox2d } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Front } from '#/shaders/front.gpu';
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

const spot = (local: d.v2f) => {
    'use gpu';
    const far = 2 * std.length(local);
    const wedge = std.acos(std.clamp(1 / std.max(far, 1), 0, 1));
    return std.min((Math.PI * far * far) / 4 - far * far * wedge + std.sqrt(std.max(far * far - 1, 0)), 1);
};

const threshold = (screen: number, order: number, pixel: d.v2f, site: d.v2f, local: d.v2f) => {
    'use gpu';
    const arms = std.abs(local).mul(2);
    switch (d.i32(screen)) {
        case 2: {
            return ordered(site, order);
        }
        case 3: {
            return std.fract(52.9829 * std.fract(std.dot(site, d.vec2f(0.0671, 0.0058))));
        }
        case 4: {
            return Random.scramble(d.vec3f(std.floor(pixel), 5)).x;
        }
        case 5: {
            return spot(local);
        }
        case 6: {
            return arms.y;
        }
        case 7: {
            const arm = 1 - std.min(arms.x, arms.y);
            return 1 - arm * arm;
        }
        default: {
            return 0.5;
        }
    }
};

const luma = d.vec3f(0.2126, 0.7152, 0.0722);

const glow = (uv: d.v2f, spread: number, from: number, colored: boolean) => {
    'use gpu';
    const size = Site.drawing.size();
    const last = std.floor(std.log2(std.min(size.x, size.y)));
    const first = std.clamp(std.log2(std.max((spread * size.x) / Site.box().x, 1)), 0, last);
    let sum = d.vec4f();
    let octaves = d.f32(0);
    for (let level = d.i32(first); level <= d.i32(last); level += 1) {
        const light = Site.drawing.smooth(uv, level);
        const bright = std.select(light.w, std.dot(light.rgb, luma), colored);
        const share = std.saturate(1 + d.f32(level) - first);
        sum = sum.add(light.mul((share * std.max(bright - from, 0)) / std.max(bright, 1e-4)));
        octaves += share;
    }
    return sum.div(octaves);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ToneMap = {
    vertex: Stage.vertex(),
    screens: ['none', 'step', 'ordered', 'interleaved', 'noise', 'dot', 'line', 'cross'],
    ...Program.plain(
        {
            colored: 0,
            over: 0,
            beneath: 0,
            gradientMap: 0,
            size: 1,
            aspect: 1,
            angle: 0,
            levels: 2,
            screen: 0,
            order: 3,
            gap: 0,
            roundness: 0,
            swell: 0,
            ink: 0,
            line: 0,
            gain: 1,
            bias: 0,
            toe: 0,
            knee: 0.85,
            halo: 0,
            haloFrom: 0,
            spread: 4,
            relief: 0,
            azimuth: 315,
            elevation: 45,
            shine: 0,
            gloss: 40,
            front: 1,
            frontFrom: [0.5, 0.5],
            frontAlong: [0, 0],
            frontWidth: 0.2,
            frontScatter: 0,
            frontTrail: 0,
            frontLight: 0,
            frontHides: 1,
            tintShift: 0,
            tintAcross: [0, 0],
            grain: 0,
            grainRate: 0,
            opacity: 1,
        } as const,
        [
            {
                draw: (pixel, look) => {
                    'use gpu';
                    const extent = Site.extent();
                    const density = extent.x / Site.box().x;
                    const cell = std.max(std.round(d.vec2f(look.size, look.size * look.aspect).mul(density)), d.vec2f(1));
                    const grid = Site.rotate(pixel, look.angle).div(cell);
                    const site = std.floor(grid);
                    const local = std.fract(grid).sub(0.5);
                    const texels = Site.drawing.size();
                    const fitted = std.length(texels.sub(std.ceil(extent.div(cell)))) < 0.5 && look.angle === 0;
                    const middle = std.select(Site.rotate(site.add(0.5).mul(cell), -look.angle).div(extent), site.add(0.5).div(texels), fitted);
                    const share = d.vec2f(middle.x, 1 - middle.y);
                    const small = texels.x < extent.x && cell.x === 1;
                    const colored = look.colored > 0.5;
                    const value = std.select(Site.drawing.at(middle, 0), Site.drawing.smooth(middle, 0), small);
                    const chance = Random.scramble(d.vec3f(site, 7)).x;
                    const own = look.colored * (1 - look.gradientMap) > 0.5;
                    const mapped = std.dot(value.rgb.div(std.max(value.w, 1e-4)), luma);

                    let tone = std.select(d.vec3f(std.select(value.x, mapped, colored)), value.xyz, own);
                    let tint = std.select(value.y, 0, colored);
                    let alpha = std.select(1, value.w, colored);
                    if (look.halo > 0) {
                        const light = glow(middle, look.spread, look.haloFrom, colored).mul(look.halo);
                        const bright = std.select(light.w, std.dot(light.rgb, luma), colored);
                        tint = std.select(std.mix(tint, light.z / std.max(light.w, 1e-4), light.w / std.max(light.w + std.max(value.x, 0), 1e-4)), tint, colored);
                        tone = tone.add(std.select(d.vec3f(bright), light.rgb, own));
                        alpha = std.saturate(alpha + std.select(0, bright, own));
                    }
                    if (look.relief > 0) {
                        const step = std.max(extent.div(texels), cell);
                        const weights = std.select(d.vec3f(1, 0, 0), luma, colored);
                        const right = std.dot(Site.drawing.smooth(middle.add(d.vec2f(step.x / extent.x, 0)), 0).rgb, weights);
                        const above = std.dot(Site.drawing.smooth(middle.add(d.vec2f(0, step.y / extent.y)), 0).rgb, weights);
                        const rise = d.vec2f(right, above).sub(std.dot(Site.drawing.smooth(middle, 0).rgb, weights));
                        const facing = std.normalize(d.vec3f(rise.mul(-look.relief * std.min(extent.x, extent.y)).div(step), 1));
                        const turn = std.radians(look.azimuth);
                        const height = std.radians(look.elevation);
                        const sun = d.vec3f(std.cos(turn) * std.cos(height), -std.sin(turn) * std.cos(height), std.sin(height));
                        const between = std.normalize(sun.add(d.vec3f(0, 0, 1)));
                        tone = tone.mul(std.max(std.dot(facing, sun), 0) / std.max(sun.z, 1e-4)).add(look.shine * std.pow(std.max(std.dot(facing, between), 0), look.gloss) * alpha);
                    }
                    const order = Front.order(share, look.frontFrom, look.frontAlong, chance, look.frontScatter);
                    const shown = std.mix(1, Front.crossed(order, look.front, look.frontWidth), look.frontHides);
                    const crest = look.frontLight * Front.crest(order, look.front, look.frontWidth, look.frontTrail);
                    const bright = tone
                        .mul(look.gain)
                        .add(look.bias)
                        .mul(shown)
                        .add(crest * alpha);
                    const rounded = std.max(bright, d.vec3f());
                    const toed = rounded
                        .mul(rounded)
                        .mul(1 + look.toe)
                        .div(std.max(rounded.add(look.toe), d.vec3f(1e-4)));
                    const excess = std.max(toed.sub(look.knee), d.vec3f());
                    const held = std.min(toed, d.vec3f(look.knee)).add(excess.div(excess.div(std.max(1 - look.knee, 1e-4)).add(1)));
                    const body = std.select(1, std.max(alpha, 1e-4), own);
                    const lit = std.select(held, linearToSrgb(held.div(body)).mul(body), colored);

                    const steps = look.levels - 1;
                    const grain = look.grain * (Random.scramble(d.vec3f(std.floor(pixel), 9 + Site.beat())).y - 0.5);
                    const grained = std.saturate(lit.add(grain * alpha));
                    const cut = threshold(look.screen, look.order, pixel, site, local);
                    const soft = std.fwidth(cut);
                    const rest = std.fract(grained.mul(steps));
                    const over = std.select(std.step(d.vec3f(cut), rest), std.smoothstep(d.vec3f(cut - soft), d.vec3f(cut + soft), rest), look.screen > 4.5);
                    const level = std.select(std.min(std.floor(grained.mul(steps)).add(over).div(steps), d.vec3f(1)), grained, look.screen === 0);
                    const inked = std.mix(level, grained.mul(std.step(d.vec3f(1e-4), level)), look.ink);
                    const filled = std.mix(1, std.sqrt(std.saturate(level.x)), look.swell);
                    const mark = d.vec2f(0.5 - look.gap * 0.5).mul(filled);
                    const cover = std.select(1 - std.smoothstep(-0.5, 0.5, sdRoundedBox2d(local, mark, look.roundness * mark.x) * std.min(cell.x, cell.y)), 1, look.gap + look.roundness + look.swell === 0);
                    const contour = std.select(Site.stripes(lit.x * look.levels, std.max(std.fwidth(lit.x * look.levels), 1e-5), look.line * density), 1, look.line === 0);

                    const row = tint + look.tintShift + std.dot(share.sub(0.5), look.tintAcross);
                    const whole = std.select(Site.shade(std.mix(inked.x, 1, look.swell * std.step(1e-4, level.x)), row), d.vec4f(std.min(inked, d.vec3f(alpha)), alpha), own).mul(std.select(1, alpha, colored && !own));
                    const drawn = whole.mul(cover * contour * look.opacity * std.select(1, shown, own));
                    const covered = drawn.add(Site.encoded(Site.source(Site.uv(d.vec2f()), 0)).mul(look.over * (1 - drawn.a)));
                    const noise = (Random.scramble(d.vec3f(std.floor(pixel), 11)).x - 0.5) * 0.7 * std.step(look.screen, 0.5);
                    return std.select(d.vec4f(std.clamp(covered.rgb.add(noise / 255), d.vec3f(), d.vec3f(covered.a)), covered.a), Site.linear(covered), look.beneath > 0.5);
                },
            },
        ],
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToneMap };
