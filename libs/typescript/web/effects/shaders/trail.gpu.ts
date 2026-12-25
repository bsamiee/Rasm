import { sdLine } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Trail = Program.field({
    params: { at: [0, 0], radius: 0.06, force: 1, decay: 1.6, spread: 0.3 },
    quality: 0.5,
    draw: (p, params, before) => {
        'use gpu';
        const around = Site.previous(Site.uv(d.vec2f(1, 0)), 0)
            .add(Site.previous(Site.uv(d.vec2f(-1, 0)), 0))
            .add(Site.previous(Site.uv(d.vec2f(0, 1)), 0))
            .add(Site.previous(Site.uv(d.vec2f(0, -1)), 0))
            .mul(0.25);
        const kept = std.mix(Site.previous(Site.uv(d.vec2f(0, 0)), 0).x, around.x, params.spread) * std.exp(-Site.delta() * params.decay);
        const off = sdLine(p, before.at, params.at.add(1e-5)) / params.radius;
        return d.vec2f(std.saturate(std.max(kept, params.force * std.exp(-off * off))), std.saturate(kept));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Trail };
