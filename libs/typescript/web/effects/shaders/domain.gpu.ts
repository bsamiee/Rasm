import { d, std, tgpu } from 'typegpu';
import { Site } from '#/shaders/site.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [VALUES] --------------------------------------------------------------------------

const PARAMS = { center: [0.5, 0.5], scale: 1, pitch: 0, rotation: 0, tilt: 0, lens: [0.5, 0.5], lensRadius: 0.3, lensStrength: 0 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const layout = tgpu.bindGroupLayout({ domainValues: { uniform: Stage.uniforms(PARAMS) } });

const Domain = {
    params: PARAMS,
    place: (pixel: d.v2f) => {
        'use gpu';
        const space = layout.$.domainValues;
        const extent = Site.extent();
        const box = Site.box();
        const shorter = std.min(extent.x, extent.y);
        const from = pixel.sub(space.center.mul(extent)).div(shorter);
        const toward = pixel.sub(space.lens.mul(extent)).div(shorter);
        const bent = from.sub(toward.mul(space.lensStrength * std.exp(-std.dot(toward, toward) / std.max(space.lensRadius * space.lensRadius, 1e-6))));
        const tilt = std.radians(space.tilt);
        const fall = std.cos(tilt) - bent.y * std.sin(tilt) * 2;
        const plane = d.vec2f(bent.x * std.cos(tilt), bent.y).div(std.max(fall, 1e-4));
        const units = space.scale * std.select(1, std.min(box.x, box.y) / std.max(space.pitch, 1e-4), space.pitch > 0);
        return d.vec3f(Site.rotate(plane, space.rotation).mul(units), std.select(std.smoothstep(0, 0.35, fall), 1, space.tilt === 0));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Domain };
