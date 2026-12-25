import { sdLine } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { Program } from '#/shaders/program.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ripples = Program.field({
    params: { at: [0.5, 0.5], radius: 0.04, force: 0, speed: 0.5, damping: 1.2 },
    across: 128,
    rate: 120,
    settles: 6,
    initial: [0.5, 0.5],
    draw: (_p, params, before) => {
        'use gpu';
        const uv = Site.uv(d.vec2f());
        const texel = d.vec2f(1).div(Site.extent());
        const still = Site.previous.at(uv, 0).xy.mul(2).sub(1);
        const around = Site.previous.at(uv.add(d.vec2f(texel.x, 0)), 0).x + Site.previous.at(uv.sub(d.vec2f(texel.x, 0)), 0).x + Site.previous.at(uv.add(d.vec2f(0, texel.y)), 0).x + Site.previous.at(uv.sub(d.vec2f(0, texel.y)), 0).x;
        const p = Site.position.$.div(Domain.shorter());
        const from = Domain.seat(before.at).div(Domain.shorter());
        const to = Domain.seat(params.at).div(Domain.shorter());
        const off = sdLine(p, from, to.add(1e-5)) / params.radius;
        const push = params.force * std.saturate(std.length(to.sub(from)) / params.radius) + std.abs(params.force - before.force);
        const travel = std.min(params.speed * Site.delta() * Domain.shorter(), Math.SQRT1_2);
        const next = still.x + (still.x - still.y) * std.exp(-params.damping * Site.delta()) + (around * 2 - 4 - 4 * still.x) * travel * travel - push * (1 - off * off) * std.exp(-off * off);
        return d.vec2f(std.clamp(next, -1, 1) * 0.5 + 0.5, still.x * 0.5 + 0.5);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ripples };
