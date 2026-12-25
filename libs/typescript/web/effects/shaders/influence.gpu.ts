import { sdLine } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Program } from '#/shaders/program.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const around = (from: d.v2f, degrees: number) => {
    'use gpu';
    return ShaderInputs.rotate(from, degrees).sub(from);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Influence = Program.plain({ position: [0.5, 0.5], presence: 1, radius: 0.2, push: 0, turn: 0, drag: 0, bounce: 0, duration: 0, spread: 0, light: 0, lift: 0, life: 0, ringSpeed: 0.7, ringWidth: 0.08, ringLife: 1.5, ringPush: 0, ringTurn: 0, ringLight: 0, ringLift: 0, ringWaves: 0 }, [
    {
        draw: (_p, params, before) => {
            'use gpu';
            const p = ShaderInputs.position.$.div(Domain.shorter());
            const to = Domain.seat(params.position).div(Domain.shorter());
            const start = Domain.seat(before.position).div(Domain.shorter());
            const stroke = to.sub(start).mul(std.min(params.presence, before.presence));
            const from = p.sub(to);
            const near = params.presence * std.exp(-std.dot(from, from) / (params.radius * params.radius));
            const off = sdLine(p, start, to.add(1e-5)) / params.radius;
            const uv = ShaderInputs.uv(d.vec2f());
            const texel = d.vec2f(1).div(ShaderInputs.extent());
            const beside = ShaderInputs.previous
                .sampleLevel(uv.add(d.vec2f(texel.x, 0)), 0)
                .add(ShaderInputs.previous.sampleLevel(uv.sub(d.vec2f(texel.x, 0)), 0))
                .add(ShaderInputs.previous.sampleLevel(uv.add(d.vec2f(0, texel.y)), 0))
                .add(ShaderInputs.previous.sampleLevel(uv.sub(d.vec2f(0, texel.y)), 0))
                .div(4);
            const springState = std.mix(ShaderInputs.previous.sampleLevel(uv, 0), beside, 1 - std.exp(-params.spread * ShaderInputs.delta()));
            const goal = from.mul(params.push * near).add(around(from, params.turn * near).mul(-1));
            const ratio = 1 - std.clamp(params.bounce, 0, 0.99);
            const pace = (2 * Math.PI) / std.max(params.duration, 1e-4);
            const swing = pace * std.sqrt(std.max(1 - ratio * ratio, 1e-4));
            const cosineAmplitude = springState.xy.add(stroke.mul(params.drag * std.exp(-off * off))).sub(goal);
            const sineAmplitude = springState.zw.add(cosineAmplitude.mul(ratio * pace)).div(swing);
            const angle = swing * ShaderInputs.delta();
            const left = std.exp(-ratio * pace * ShaderInputs.delta());
            const oscillation = cosineAmplitude.mul(std.cos(angle)).add(sineAmplitude.mul(std.sin(angle)));
            const oscillationRate = sineAmplitude
                .mul(std.cos(angle))
                .sub(cosineAmplitude.mul(std.sin(angle)))
                .mul(swing);
            return std.select(d.vec4f(goal, d.vec2f()), d.vec4f(goal.add(oscillation.mul(left)), oscillationRate.sub(oscillation.mul(ratio * pace)).mul(left)), params.duration > 0);
        },
    },
    {
        draw: (_p, params, before) => {
            'use gpu';
            const p = ShaderInputs.position.$.div(Domain.shorter());
            const off = sdLine(p, Domain.seat(before.position).div(Domain.shorter()), Domain.seat(params.position).div(Domain.shorter()).add(1e-5)) / params.radius;
            const fadedGlow = ShaderInputs.previous.sampleLevel(ShaderInputs.uv(d.vec2f()), 0).x * std.exp(-ShaderInputs.delta() / std.max(params.life, 1e-4));
            return d.vec4f(std.max(fadedGlow, params.presence * std.exp(-off * off)), 0, 0, 1);
        },
    },
    {
        draw: (_p, params) => {
            'use gpu';
            const p = ShaderInputs.position.$.div(Domain.shorter());
            const uv = ShaderInputs.uv(d.vec2f());
            const glow = ShaderInputs.passes[1].sampleLevel(uv, 0).x;
            let moved = ShaderInputs.passes[0].sampleLevel(uv, 0).xy;
            let light = glow * params.light;
            let lift = glow * params.lift;
            for (let index = 0; index < d.i32(ShaderInputs.presses()); index += 1) {
                const press = ShaderInputs.press(index);
                const from = p.sub(Domain.seat(press.xy).div(Domain.shorter()));
                const far = std.length(from);
                const left = std.saturate(1 - press.z / params.ringLife);
                const strength = ShaderInputs.strength(index) * left * left * std.smoothstep(0, params.ringWidth / params.ringSpeed, press.z);
                const ringOffset = (far - params.ringSpeed * press.z) / params.ringWidth;
                const crest = strength * std.exp(-ringOffset * ringOffset);
                const wave = crest * std.cos(2 * Math.PI * params.ringWaves * ringOffset);
                const reach = far / params.radius;
                moved = moved.add(from.div(std.max(far, params.ringWidth)).mul(params.ringPush * wave)).sub(around(from, params.ringTurn * strength * std.exp(-reach * reach)));
                light += params.ringLight * crest;
                lift += params.ringLift * wave;
            }
            return d.vec4f(moved, light, lift);
        },
    },
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Influence };
