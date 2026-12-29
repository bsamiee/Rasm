import { d, std, tgpu } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Random } from '#/shaders/random.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [VALUES] --------------------------------------------------------------------------

const PARAMS = { center: [0.5, 0.5], scale: 1, pitch: 0, rotation: 0, tilt: [0, 0], horizon: 0.35, bend: [0, 0], polar: 0, twist: 0, warp: 0, warpScale: 1, warpSpeed: 0, warpRounds: 1 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const layout = tgpu.bindGroupLayout({ domainValues: { uniform: Stage.uniforms(PARAMS) } });

const seat = (share: d.v2f) => {
    'use gpu';
    const extent = ShaderInputs.frame.$.extent;
    const bleed = ShaderInputs.frame.$.bleed * (extent.x / ShaderInputs.frame.$.box.x);
    return d
        .vec2f(share.x, 1 - share.y)
        .mul(extent.sub(2 * bleed))
        .add(bleed);
};

const shorter = () => {
    'use gpu';
    const extent = ShaderInputs.frame.$.extent;
    return std.min(extent.x, extent.y) - 2 * ShaderInputs.frame.$.bleed * (extent.x / ShaderInputs.frame.$.box.x);
};

const units = () => {
    'use gpu';
    const space = layout.$.domainValues;
    const box = ShaderInputs.frame.$.box;
    return space.scale * std.select(1, (std.min(box.x, box.y) - 2 * ShaderInputs.frame.$.bleed) / std.max(space.pitch, 1e-4), space.pitch > 0);
};

const flat = (pixel: d.v2f, moved: d.v2f) => {
    'use gpu';
    const space = layout.$.domainValues;
    const from = pixel.sub(seat(space.center)).div(shorter()).sub(moved);
    const tilt = d.vec2f(std.radians(space.tilt.x), std.radians(space.tilt.y));
    const xAxis = d.vec3f(std.cos(tilt.y), 0, -std.sin(tilt.y));
    const yAxis = d.vec3f(-std.sin(tilt.x) * std.sin(tilt.y), std.cos(tilt.x), -std.sin(tilt.x) * std.cos(tilt.y));
    const normal = std.cross(xAxis, yAxis);
    const fall = normal.z - 2 * std.dot(normal.xy, from);
    const ray = d
        .vec3f(from, 0)
        .mul(normal.z)
        .add(d.vec3f(0, 0, -std.dot(normal.xy, from)))
        .div(std.max(fall, 1e-4));
    const level = d.vec2f(std.dot(ray, xAxis), std.dot(ray, yAxis));
    const plane = level.add(space.bend.mul(level.y * level.y));
    const reach = std.log(std.max(std.length(plane), 1e-6));
    const wound = d.vec2f(ShaderInputs.bearing(plane) + space.twist * reach, reach);
    const lit = std.select(std.smoothstep(0, std.max(space.horizon, 1e-4), fall), 1, std.abs(space.tilt.x) + std.abs(space.tilt.y) === 0);
    return d.vec3f(ShaderInputs.rotate(std.select(plane, wound, space.polar > 0.5), space.rotation).mul(units()), lit);
};

const Domain = {
    params: PARAMS,
    seat,
    shorter,
    point: (share: d.v2f) => {
        'use gpu';
        return flat(seat(share), d.vec2f()).xy;
    },
    place: (pixel: d.v2f, moved: d.v2f) => {
        'use gpu';
        const space = layout.$.domainValues;
        const place = flat(pixel, moved);
        let bent = d.vec2f(place.xy);
        if (space.warp > 0) {
            for (let round = 0; round < d.i32(std.ceil(space.warpRounds)); round += 1) {
                const warpPoint = d.vec3f(bent.mul(space.warpScale), ShaderInputs.frame.$.time * space.warpSpeed + d.f32(round) * 7.3);
                bent = place.xy.add(d.vec2f(Random.gradientNoise(warpPoint.add(d.vec3f(4.1, 1.7, 0))), Random.gradientNoise(warpPoint.add(d.vec3f(8.3, 2.8, 0)))).mul(space.warp * std.saturate(space.warpRounds - d.f32(round))));
            }
        }
        return d.vec3f(bent, place.z);
    },
    share: (p: d.v2f) => {
        'use gpu';
        return p.mul(shorter()).add(seat(layout.$.domainValues.center)).div(ShaderInputs.frame.$.extent);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Domain };
