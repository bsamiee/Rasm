import { sdLine } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ripples = Program.field({
    params: { at: [0, 0], radius: 0.04, force: 0, stiffness: 0.9, damping: 0.02 },
    quality: 0.5,
    initial: [0.5, 0.5],
    draw: (p, params, before) => {
        'use gpu';
        const still = Site.previous(Site.uv(d.vec2f(0, 0)), 0)
            .mul(2)
            .sub(1);
        const around = Site.previous(Site.uv(d.vec2f(1, 0)), 0)
            .add(Site.previous(Site.uv(d.vec2f(-1, 0)), 0))
            .add(Site.previous(Site.uv(d.vec2f(0, 1)), 0))
            .add(Site.previous(Site.uv(d.vec2f(0, -1)), 0))
            .mul(0.5)
            .sub(1);
        const off = sdLine(p, before.at, params.at.add(1e-5)) / params.radius;
        const push = params.force * std.saturate(std.length(params.at.sub(before.at)) / params.radius) + std.abs(params.force - before.force);
        const next = still.x + (still.x - still.y) * (1 - params.damping) + (around.x - still.x) * params.stiffness - push * std.exp(-off * off);
        return d.vec2f(std.clamp(next, -1, 1) * 0.5 + 0.5, still.x * 0.5 + 0.5);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ripples };
