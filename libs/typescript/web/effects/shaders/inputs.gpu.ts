import { linearToSrgb, srgbToLinear } from '@typegpu/color';
import { Record } from 'effect';
import { d, std, tgpu } from 'typegpu';

// --- [VALUES] --------------------------------------------------------------------------

const texture = d.texture2d(d.f32);

const layout = tgpu.bindGroupLayout({ frameValues: { uniform: d.struct({ extent: d.vec2f, box: d.vec2f, bleed: d.f32, time: d.f32, delta: d.f32, step: d.f32, count: d.f32, presses: d.f32 }) }, linear: { sampler: 'filtering' }, rampRows: { texture }, recordRows: { texture }, pressRows: { texture } });

const position = tgpu.privateVar(d.vec2f);

// --- [OPERATIONS] ----------------------------------------------------------------------

const frame = <const Name extends string>(name: Name) => {
    const textureLayout = tgpu.bindGroupLayout(Record.singleton(name, { texture }));
    return tgpu.accessor(texture, () => textureLayout.$[name]);
};

const frameSampler = <const Name extends string>(name: Name) => {
    const image = frame(name);
    return {
        sampleLevel: (uv: d.v2f, level = 0) => {
            'use gpu';
            return std.textureSampleLevel(image.$, layout.$.linear, uv, d.f32(level));
        },
        sumNeighbors: (uv: d.v2f, level = 0) => {
            'use gpu';
            return std
                .textureSampleLevel(image.$, layout.$.linear, uv, d.f32(level), d.vec2i(1, 0))
                .add(std.textureSampleLevel(image.$, layout.$.linear, uv, d.f32(level), d.vec2i(-1, 0)))
                .add(std.textureSampleLevel(image.$, layout.$.linear, uv, d.f32(level), d.vec2i(0, 1)))
                .add(std.textureSampleLevel(image.$, layout.$.linear, uv, d.f32(level), d.vec2i(0, -1)));
        },
        size: () => {
            'use gpu';
            return d.vec2f(std.textureDimensions(image.$));
        },
        sampleBicubic: (uv: d.v2f, level = 0) => {
            'use gpu';
            const size = d.vec2f(std.textureDimensions(image.$, d.i32(level)));
            const seat = uv.mul(size).sub(0.5);
            const after = std.fract(seat);
            const before = after.mul(-1).add(1);
            const cubes = d.vec4f(before.mul(before).mul(before), after.mul(after).mul(after)).div(6);
            const near = cubes.xy.add(
                after
                    .mul(after)
                    .mul(after.mul(0.5).sub(1))
                    .add(2 / 3),
            );
            const far = near.mul(-1).add(1);
            const low = std.floor(seat).sub(0.5).add(near.sub(cubes.xy).div(near)).div(size);
            const high = std.floor(seat).add(1.5).add(cubes.zw.div(far)).div(size);
            const upper = std
                .textureSampleLevel(image.$, layout.$.linear, low, d.f32(level))
                .mul(near.x)
                .add(std.textureSampleLevel(image.$, layout.$.linear, d.vec2f(high.x, low.y), d.f32(level)).mul(far.x));
            const lower = std
                .textureSampleLevel(image.$, layout.$.linear, d.vec2f(low.x, high.y), d.f32(level))
                .mul(near.x)
                .add(std.textureSampleLevel(image.$, layout.$.linear, high, d.f32(level)).mul(far.x));
            return upper.mul(near.y).add(lower.mul(far.y));
        },
    };
};

const picture = <const Name extends string>(name: Name) => {
    const image = frame(`${name}Frame`);
    const placeName = `${name}Place` as const;
    const placeLayout = tgpu.bindGroupLayout(Record.singleton(placeName, { uniform: d.vec4f }));
    const place = tgpu.accessor(d.vec4f, () => placeLayout.$[placeName]);
    return (uv: d.v2f, level = d.f32(0)) => {
        'use gpu';
        const seat = place.$;
        const offset = uv.sub(seat.xy).div(seat.zw);
        const fills = std.step(seat.xy, d.vec2f(1e-3)).mul(std.step(d.vec2f(1 - 1e-3), seat.xy.add(seat.zw)));
        const outside = std.max(std.abs(offset.sub(0.5)).sub(0.5), d.vec2f()).mul(d.vec2f(1).sub(fills));
        const shrunk = std.log2(d.f32(std.textureDimensions(image.$).x) / (seat.z * layout.$.frameValues.extent.x));
        return std.textureSampleLevel(image.$, layout.$.linear, offset, level + std.max(shrunk, 0)).mul(1 - std.step(1e-6, outside.x + outside.y));
    };
};

const ShaderInputs = {
    position,
    light: tgpu.privateVar(d.f32),
    lift: tgpu.privateVar(d.f32),
    extent: () => {
        'use gpu';
        return d.vec2f(layout.$.frameValues.extent);
    },
    cssSize: () => {
        'use gpu';
        return d.vec2f(layout.$.frameValues.box);
    },
    bleed: () => {
        'use gpu';
        return layout.$.frameValues.bleed;
    },
    time: () => {
        'use gpu';
        return layout.$.frameValues.time;
    },
    delta: () => {
        'use gpu';
        return layout.$.frameValues.delta;
    },
    step: () => {
        'use gpu';
        return layout.$.frameValues.step;
    },
    recordCount: () => {
        'use gpu';
        return layout.$.frameValues.count;
    },
    uv: (offset = d.vec2f()) => {
        'use gpu';
        return position.$.add(offset).div(layout.$.frameValues.extent);
    },
    footprint: (p: d.v2f) => {
        'use gpu';
        return std.max(std.length(std.dpdx(p)), std.length(std.dpdy(p)));
    },
    hairline: (width: number, footprint: number) => {
        'use gpu';
        const visibleWidth = std.max(width, footprint);
        return d.vec2f(visibleWidth, width / visibleWidth);
    },
    stripes: (coordinate: number, slope: number, width: number) => {
        'use gpu';
        const off = std.abs(std.fract(coordinate + 0.5) - 0.5) / slope;
        const crowded = std.saturate(slope * std.max(width, 1));
        return std.mix(std.saturate(std.max(width, 1) * 0.5 + 0.5 - off) * std.min(width, 1), slope * width, crowded * crowded);
    },
    bearing: (p: d.v2f) => {
        'use gpu';
        return (std.select(-1, 1, p.y > 0) * std.acos(std.clamp(p.x / std.max(std.length(p), 1e-6), -1, 1))) / (2 * Math.PI);
    },
    rotate: (p: d.v2f, degrees: number) => {
        'use gpu';
        const angle = std.radians(degrees);
        return d.vec2f(p.x * std.cos(angle) + p.y * std.sin(angle), p.y * std.cos(angle) - p.x * std.sin(angle));
    },
    rampColor: (stop: number, row = d.f32(0)) => {
        'use gpu';
        return std.textureSampleLevel(layout.$.rampRows, layout.$.linear, d.vec2f(std.saturate(stop), row), d.f32(0));
    },
    luminance: (color: d.v3f) => {
        'use gpu';
        return std.dot(color, d.vec3f(0.2126, 0.7152, 0.0722));
    },
    linear: (color: d.v4f) => {
        'use gpu';
        return d.vec4f(srgbToLinear(std.max(color.rgb, d.vec3f()).div(std.max(color.a, 1e-4))).mul(color.a), color.a);
    },
    encoded: (color: d.v4f) => {
        'use gpu';
        return d.vec4f(linearToSrgb(std.max(color.rgb, d.vec3f()).div(std.max(color.a, 1e-4))).mul(color.a), color.a);
    },
    record: (index: number, column: number) => {
        'use gpu';
        return std.textureLoad(layout.$.recordRows, d.vec2i(d.i32(column), d.i32(index)), 0).xy;
    },
    presses: () => {
        'use gpu';
        return layout.$.frameValues.presses;
    },
    press: (index: number) => {
        'use gpu';
        return std.textureLoad(layout.$.pressRows, d.vec2i(0, d.i32(index)), 0);
    },
    strength: (index: number) => {
        'use gpu';
        return std.textureLoad(layout.$.pressRows, d.vec2i(1, d.i32(index)), 0).x;
    },
    influence: frameSampler('influenceFrame'),
    previous: frameSampler('previousFrame'),
    drawing: frameSampler('drawingFrame'),
    source: picture('source'),
    passes: [frameSampler('passFrame0'), frameSampler('passFrame1'), frameSampler('passFrame2'), frameSampler('passFrame3'), frameSampler('passFrame4'), frameSampler('passFrame5'), frameSampler('passFrame6'), frameSampler('passFrame7')],
    pictures: [picture('picture0'), picture('picture1'), picture('picture2'), picture('picture3')],
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShaderInputs };
