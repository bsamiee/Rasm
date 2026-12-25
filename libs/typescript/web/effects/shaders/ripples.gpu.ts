import { sdLine } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Program } from '#/shaders/program.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ripples = Program.field({
    params: { position: [0.5, 0.5], radius: 0.04, force: 0, speed: 0.5, damping: 1.2 },
    resolution: 128,
    rate: 120,
    settles: 6,
    initial: [0.5, 0.5],
    draw: (_p, params, before) => {
        'use gpu';
        const uv = ShaderInputs.uv(d.vec2f());
        const texel = d.vec2f(1).div(ShaderInputs.extent());
        const still = ShaderInputs.previous.sampleLevel(uv, 0).xy.mul(2).sub(1);
        const around = ShaderInputs.previous.sampleLevel(uv.add(d.vec2f(texel.x, 0)), 0).x + ShaderInputs.previous.sampleLevel(uv.sub(d.vec2f(texel.x, 0)), 0).x + ShaderInputs.previous.sampleLevel(uv.add(d.vec2f(0, texel.y)), 0).x + ShaderInputs.previous.sampleLevel(uv.sub(d.vec2f(0, texel.y)), 0).x;
        const p = ShaderInputs.position.$.div(Domain.shorter());
        const from = Domain.seat(before.position).div(Domain.shorter());
        const to = Domain.seat(params.position).div(Domain.shorter());
        const off = sdLine(p, from, to.add(1e-5)) / params.radius;
        const push = params.force * std.saturate(std.length(to.sub(from)) / params.radius) + std.abs(params.force - before.force);
        const travel = std.min(params.speed * ShaderInputs.delta() * Domain.shorter(), Math.SQRT1_2);
        const next = still.x + (still.x - still.y) * std.exp(-params.damping * ShaderInputs.delta()) + (around * 2 - 4 - 4 * still.x) * travel * travel - push * (1 - off * off) * std.exp(-off * off);
        return d.vec2f(std.clamp(next, -1, 1) * 0.5 + 0.5, still.x * 0.5 + 0.5);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ripples };
