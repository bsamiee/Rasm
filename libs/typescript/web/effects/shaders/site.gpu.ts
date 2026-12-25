import { Record } from 'effect';
import { d, std, tgpu } from 'typegpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const layout = tgpu.bindGroupLayout({ frameValues: { uniform: Stage.uniforms({ extent: [1, 1], box: [1, 1], time: 0, delta: 0, step: 0, count: 0 }) }, linear: { sampler: 'filtering' }, rampRows: { texture: d.texture2d(d.f32) }, recordRows: { texture: d.texture2d(d.f32) } });

const position = tgpu.privateVar(d.vec2f);

const frame = <const Name extends string>(name: Name) => {
    const held = tgpu.bindGroupLayout(Record.singleton(name, { texture: d.texture2d(d.f32) }));
    return tgpu.accessor(d.texture2d(d.f32), () => held.$[name]);
};

const drawn = (name: string) => {
    const texture = frame(name);
    return (uv: d.v2f, level: number) => {
        'use gpu';
        return std.textureSampleLevel(texture.$, layout.$.linear, uv, d.f32(level));
    };
};

const picture = (name: string) => {
    const texture = frame(name);
    return (uv: d.v2f, level: number) => {
        'use gpu';
        const size = d.vec2f(std.textureDimensions(texture.$));
        const extent = layout.$.frameValues.extent;
        const covered = size.mul(std.max(extent.x / size.x, extent.y / size.y));
        const at = uv.sub(0.5).mul(extent).div(covered);
        return std.textureSampleLevel(texture.$, layout.$.linear, d.vec2f(0.5 + at.x, 0.5 - at.y), level + std.max(std.log2(size.x / covered.x), 0));
    };
};

const Site = {
    position,
    fade: tgpu.privateVar(d.f32),
    extent: () => {
        'use gpu';
        return d.vec2f(layout.$.frameValues.extent);
    },
    box: () => {
        'use gpu';
        return d.vec2f(layout.$.frameValues.box);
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
    count: () => {
        'use gpu';
        return layout.$.frameValues.count;
    },
    uv: (offset: d.v2f) => {
        'use gpu';
        return position.$.add(offset).div(layout.$.frameValues.extent);
    },
    footprint: (p: d.v2f) => {
        'use gpu';
        return std.max(std.length(std.dpdx(p)), std.length(std.dpdy(p)));
    },
    rotate: (p: d.v2f, degrees: number) => {
        'use gpu';
        const angle = std.radians(degrees);
        return d.vec2f(p.x * std.cos(angle) + p.y * std.sin(angle), p.y * std.cos(angle) - p.x * std.sin(angle));
    },
    shade: (at: number, row: number) => {
        'use gpu';
        return std.textureSampleLevel(layout.$.rampRows, layout.$.linear, d.vec2f(std.saturate(at), row), d.f32(0));
    },
    record: (index: number, column: number) => {
        'use gpu';
        return std.textureLoad(layout.$.recordRows, d.vec2i(d.i32(column), d.i32(index)), 0).xy;
    },
    previous: drawn('previousFrame'),
    passes: [drawn('passFrame0'), drawn('passFrame1'), drawn('passFrame2'), drawn('passFrame3'), drawn('passFrame4'), drawn('passFrame5'), drawn('passFrame6'), drawn('passFrame7')],
    pictures: [picture('pictureFrame0'), picture('pictureFrame1'), picture('pictureFrame2'), picture('pictureFrame3')],
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Site };
