import { linearToSrgb } from '@typegpu/color';
import { sdRoundedBox2d } from '@typegpu/sdf';
import { type TgpuFragmentFn, d, std, tgpu } from 'typegpu';
import { Front } from '#/shaders/front.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Random } from '#/shaders/random.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [VALUES] --------------------------------------------------------------------------

const PARAMS = {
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
    frontDirection: [0, 0],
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
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const layout = tgpu.bindGroupLayout({ toneValues: { uniform: Stage.uniforms(PARAMS) }, layerValues: { uniform: Stage.uniforms({ colored: 0, over: 0, beneath: 0, beat: 0 }) } });

const orderedThreshold = (site: d.v2f, order: number) => {
    'use gpu';
    let cell = d.vec2i(site);
    let sum = d.i32(0);
    for (let bit = 0; bit < d.i32(order); bit += 1) {
        sum = sum * 4 + (((cell.x & 1) ^ (cell.y & 1)) * 2 + (cell.y & 1));
        cell = d.vec2i(cell.x >> d.u32(1), cell.y >> d.u32(1));
    }
    return (d.f32(sum) + 0.5) / std.exp2(order * 2);
};

const spot = (local: d.v2f) => {
    'use gpu';
    const far = 2 * std.length(local);
    const wedge = std.acos(std.clamp(1 / std.max(far, 1), 0, 1));
    return std.min((Math.PI * far * far) / 4 - far * far * wedge + std.sqrt(std.max(far * far - 1, 0)), 1);
};

const threshold = (pixel: d.v2f, site: d.v2f, local: d.v2f) => {
    'use gpu';
    const arms = std.abs(local).mul(2);
    switch (d.i32(layout.$.toneValues.screen)) {
        case 2: {
            return orderedThreshold(site, layout.$.toneValues.order);
        }
        case 3: {
            return std.fract(52.9829 * std.fract(std.dot(site, d.vec2f(0.0671, 0.0058))));
        }
        case 4: {
            return Random.hash(d.vec3f(std.floor(pixel), 5)).x;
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

const glow = (uv: d.v2f) => {
    'use gpu';
    const size = ShaderInputs.drawing.size();
    const last = std.floor(std.log2(std.min(size.x, size.y)));
    const first = std.clamp(std.log2(std.max((layout.$.toneValues.spread * size.x) / ShaderInputs.cssSize().x, 1)), 0, last);
    let sum = d.vec4f();
    let octaves = d.f32(0);
    for (let level = d.i32(first); level <= d.i32(last); level += 1) {
        const light = ShaderInputs.drawing.sampleBicubic(uv, level);
        const bright = std.select(light.w, ShaderInputs.luminance(light.rgb), layout.$.layerValues.colored > 0.5);
        const share = std.saturate(1 + d.f32(level) - first);
        sum = sum.add(light.mul((share * std.max(bright - layout.$.toneValues.haloFrom, 0)) / std.max(bright, 1e-4)));
        octaves += share;
    }
    return sum.mul(layout.$.toneValues.halo / octaves);
};

const height = (uv: d.v2f) => {
    'use gpu';
    const texel = ShaderInputs.drawing.sampleBicubic(uv, 0);
    return std.select(texel.x, ShaderInputs.luminance(texel.rgb), layout.$.layerValues.colored > 0.5);
};

const relief = (uv: d.v2f, step: d.v2f) => {
    'use gpu';
    const look = layout.$.toneValues;
    const extent = ShaderInputs.extent();
    const beside = step.div(extent);
    const rise = d.vec2f(height(uv.add(d.vec2f(beside.x, 0))), height(uv.add(d.vec2f(0, beside.y)))).sub(height(uv));
    const facing = std.normalize(d.vec3f(rise.mul(-look.relief * std.min(extent.x, extent.y)).div(step), 1));
    const turn = std.radians(look.azimuth);
    const lift = std.radians(look.elevation);
    const sun = d.vec3f(std.cos(turn) * std.cos(lift), -std.sin(turn) * std.cos(lift), std.sin(lift));
    const between = std.normalize(sun.add(d.vec3f(0, 0, 1)));
    return d.vec2f(std.max(std.dot(facing, sun), 0) / std.max(sun.z, 1e-4), look.shine * std.pow(std.max(std.dot(facing, between), 0), look.gloss));
};

const curve = (tone: d.v3f) => {
    'use gpu';
    const look = layout.$.toneValues;
    const bright = std.max(tone, d.vec3f());
    const toed = bright
        .mul(bright)
        .mul(1 + look.toe)
        .div(std.max(bright.add(look.toe), d.vec3f(1e-4)));
    const excess = std.max(toed.sub(look.knee), d.vec3f());
    return std.min(toed, d.vec3f(look.knee)).add(excess.div(excess.div(std.max(1 - look.knee, 1e-4)).add(1)));
};

const applyScreen = (tone: d.v3f, cut: number) => {
    'use gpu';
    const look = layout.$.toneValues;
    const steps = look.levels - 1;
    const soft = std.fwidth(cut);
    const rest = std.fract(tone.mul(steps));
    const over = std.select(std.step(d.vec3f(cut), rest), std.smoothstep(d.vec3f(cut - soft), d.vec3f(cut + soft), rest), look.screen > 4.5);
    return std.min(std.floor(tone.mul(steps)).add(over).div(steps), d.vec3f(1));
};

const mapTone = (pixel: d.v2f) => {
    'use gpu';
    const look = layout.$.toneValues;
    const layer = layout.$.layerValues;
    const extent = ShaderInputs.extent();
    const density = extent.x / ShaderInputs.cssSize().x;
    const cell = std.max(std.round(d.vec2f(look.size, look.size * look.aspect).mul(density)), d.vec2f(1));
    const grid = ShaderInputs.rotate(pixel, look.angle).div(cell);
    const site = std.floor(grid);
    const local = std.fract(grid).sub(0.5);
    const texels = ShaderInputs.drawing.size();
    const isCellAligned = std.length(texels.sub(std.ceil(extent.div(cell)))) < 0.5 && look.angle === 0;
    const middle = std.select(ShaderInputs.rotate(site.add(0.5).mul(cell), -look.angle).div(extent), site.add(0.5).div(texels), isCellAligned);
    const share = d.vec2f(middle.x, 1 - middle.y);
    const value = std.select(ShaderInputs.drawing.sampleLevel(middle, 0), ShaderInputs.drawing.sampleBicubic(middle, 0), texels.x < extent.x && cell.x === 1);
    const colored = layer.colored > 0.5;
    const own = colored && look.gradientMap < 0.5;

    let tone = std.select(d.vec3f(std.select(value.x, ShaderInputs.luminance(value.rgb.div(std.max(value.w, 1e-4))), colored)), value.rgb, own);
    let tint = std.select(value.y, 0, colored);
    let alpha = std.select(1, value.w, colored);
    if (look.halo > 0) {
        const light = glow(middle);
        const bright = std.select(light.w, ShaderInputs.luminance(light.rgb), colored);
        tint = std.select(std.mix(tint, light.z / std.max(light.w, 1e-4), light.w / std.max(light.w + std.max(value.x, 0), 1e-4)), tint, colored);
        tone = tone.add(std.select(d.vec3f(bright), light.rgb, own));
        alpha = std.saturate(alpha + std.select(0, bright, own));
    }
    if (look.relief > 0) {
        const lit = relief(middle, std.max(extent.div(texels), cell));
        tone = tone.mul(lit.x).add(lit.y * alpha);
    }
    tone = tone.mul(look.gain).add(look.bias);
    let frontCoverage = d.f32(1);
    if (look.front < 1) {
        const order = Front.order(share, look.frontFrom, look.frontDirection, Random.hash(d.vec3f(site, 7)).x, look.frontScatter);
        frontCoverage = std.mix(1, Front.coverage(order, look.front, look.frontWidth), look.frontHides);
        tone = tone.mul(frontCoverage).add(look.frontLight * Front.crest(order, look.front, look.frontWidth, look.frontTrail) * alpha);
    }
    const body = std.select(1, std.max(alpha, 1e-4), own);
    const kneeColor = curve(tone);
    const lit = std.select(kneeColor, linearToSrgb(kneeColor.div(body)).mul(body), colored);
    const grained = std.saturate(lit.add(look.grain * alpha * (Random.hash(d.vec3f(std.floor(pixel), 9 + layer.beat)).y - 0.5)));

    let level = d.vec3f(grained);
    let inked = d.vec3f(grained);
    if (look.screen > 0.5) {
        level = applyScreen(grained, threshold(pixel, site, local));
        inked = std.mix(level, grained.mul(std.step(d.vec3f(1e-4), level)), look.ink);
    }
    let cover = d.f32(1);
    if (look.gap + look.roundness + look.swell > 0) {
        const reach = d.vec2f(0.5 - look.gap * 0.5).mul(std.mix(1, std.sqrt(std.saturate(level.x)), look.swell));
        cover = 1 - std.smoothstep(-0.5, 0.5, sdRoundedBox2d(local, reach, look.roundness * reach.x) * std.min(cell.x, cell.y));
    }
    if (look.line > 0) {
        cover *= ShaderInputs.stripes(lit.x * look.levels, std.max(std.fwidth(lit.x * look.levels), 1e-5), look.line * density);
    }

    const row = tint + look.tintShift + std.dot(share.sub(0.5), look.tintAcross);
    const whole = std.select(ShaderInputs.rampColor(std.mix(inked.x, 1, look.swell * std.step(1e-4, level.x)), row).mul(alpha), d.vec4f(std.min(inked, d.vec3f(alpha)), alpha), own);
    const layerColor = whole.mul(cover * look.opacity * std.select(1, frontCoverage, own));
    const compositeColor = layerColor.add(ShaderInputs.encoded(ShaderInputs.source(ShaderInputs.uv(d.vec2f()), 0)).mul(layer.over * (1 - layerColor.a)));
    const noise = (Random.hash(d.vec3f(std.floor(pixel), 11)).x - 0.5) * 0.7 * std.step(look.screen, 0.5);
    return std.select(d.vec4f(std.clamp(compositeColor.rgb.add(noise / 255), d.vec3f(), d.vec3f(compositeColor.a)), compositeColor.a), ShaderInputs.linear(compositeColor), layer.beneath > 0.5);
};

const main: TgpuFragmentFn = tgpu.fragmentFn({ in: { pixel: d.builtin.position }, out: d.vec4f })(({ pixel }) => {
    'use gpu';
    ShaderInputs.position.$ = d.vec2f(pixel.xy);
    return mapTone(pixel.xy);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ToneMap = { params: PARAMS, screens: ['none', 'step', 'ordered', 'interleaved', 'noise', 'dot', 'line', 'cross'], vertex: Stage.vertex(), fragment: Stage.fragment(main) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToneMap };
