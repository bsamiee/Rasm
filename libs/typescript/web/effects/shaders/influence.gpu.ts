import { sdLine } from '@typegpu/sdf';
import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { Program } from '#/shaders/program.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const around = (from: d.v2f, degrees: number) => {
    'use gpu';
    return Site.rotate(from, degrees).sub(from);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Influence = Program.plain({ at: [0.5, 0.5], presence: 1, radius: 0.2, push: 0, turn: 0, drag: 0, bounce: 0, duration: 0, spread: 0, light: 0, lift: 0, life: 0, ringSpeed: 0.7, ringWidth: 0.08, ringLife: 1.5, ringPush: 0, ringTurn: 0, ringLight: 0, ringLift: 0, ringWaves: 0 }, [
    {
        draw: (_p, params, before) => {
            'use gpu';
            const p = Site.position.$.div(Domain.shorter());
            const to = Domain.seat(params.at).div(Domain.shorter());
            const start = Domain.seat(before.at).div(Domain.shorter());
            const stroke = to.sub(start).mul(std.min(params.presence, before.presence));
            const from = p.sub(to);
            const near = params.presence * std.exp(-std.dot(from, from) / (params.radius * params.radius));
            const off = sdLine(p, start, to.add(1e-5)) / params.radius;
            const uv = Site.uv(d.vec2f());
            const texel = d.vec2f(1).div(Site.extent());
            const beside = Site.previous
                .at(uv.add(d.vec2f(texel.x, 0)), 0)
                .add(Site.previous.at(uv.sub(d.vec2f(texel.x, 0)), 0))
                .add(Site.previous.at(uv.add(d.vec2f(0, texel.y)), 0))
                .add(Site.previous.at(uv.sub(d.vec2f(0, texel.y)), 0))
                .div(4);
            const held = std.mix(Site.previous.at(uv, 0), beside, 1 - std.exp(-params.spread * Site.delta()));
            const goal = from.mul(params.push * near).add(around(from, params.turn * near).mul(-1));
            const ratio = 1 - std.clamp(params.bounce, 0, 0.99);
            const pace = (2 * Math.PI) / std.max(params.duration, 1e-4);
            const swing = pace * std.sqrt(std.max(1 - ratio * ratio, 1e-4));
            const pulled = held.xy.add(stroke.mul(params.drag * std.exp(-off * off))).sub(goal);
            const pushed = held.zw.add(pulled.mul(ratio * pace)).div(swing);
            const angle = swing * Site.delta();
            const left = std.exp(-ratio * pace * Site.delta());
            const placed = pulled.mul(std.cos(angle)).add(pushed.mul(std.sin(angle)));
            const turned = pushed
                .mul(std.cos(angle))
                .sub(pulled.mul(std.sin(angle)))
                .mul(swing);
            return std.select(d.vec4f(goal, d.vec2f()), d.vec4f(goal.add(placed.mul(left)), turned.sub(placed.mul(ratio * pace)).mul(left)), params.duration > 0);
        },
    },
    {
        draw: (_p, params, before) => {
            'use gpu';
            const p = Site.position.$.div(Domain.shorter());
            const off = sdLine(p, Domain.seat(before.at).div(Domain.shorter()), Domain.seat(params.at).div(Domain.shorter()).add(1e-5)) / params.radius;
            const kept = Site.previous.at(Site.uv(d.vec2f()), 0).x * std.exp(-Site.delta() / std.max(params.life, 1e-4));
            return d.vec4f(std.max(kept, params.presence * std.exp(-off * off)), 0, 0, 1);
        },
    },
    {
        draw: (_p, params) => {
            'use gpu';
            const p = Site.position.$.div(Domain.shorter());
            const uv = Site.uv(d.vec2f());
            const glow = Site.passes[1].at(uv, 0).x;
            let moved = Site.passes[0].at(uv, 0).xy;
            let light = glow * params.light;
            let lift = glow * params.lift;
            for (let index = 0; index < d.i32(Site.presses()); index += 1) {
                const press = Site.press(index);
                const from = p.sub(Domain.seat(press.xy).div(Domain.shorter()));
                const far = std.length(from);
                const left = std.saturate(1 - press.z / params.ringLife);
                const strength = Site.strength(index) * left * left * std.smoothstep(0, params.ringWidth / params.ringSpeed, press.z);
                const across = (far - params.ringSpeed * press.z) / params.ringWidth;
                const crest = strength * std.exp(-across * across);
                const wave = crest * std.cos(2 * Math.PI * params.ringWaves * across);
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
