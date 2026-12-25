import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Program } from '#/shaders/program.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Contours = Program.field({
    params: { threshold: 0.5, luminance: 0, spacing: 0.05, width: 0.006, offset: 0, reach: 0.4, outside: 1, inside: 0, body: 0 },
    passes: [
        {
            steps: 'halving',
            draw: (p, params) => {
                'use gpu';
                const texel = ShaderInputs.encoded(ShaderInputs.source(Domain.share(p), 0));
                const covered = std.mix(texel.a, ShaderInputs.luminance(texel.rgb), params.luminance) > params.threshold;
                let near = std.select(d.vec4f(1e4, 0, 0, 0), d.vec4f(0, 0, 1e4, 0), covered);
                if (ShaderInputs.step() > 0) {
                    near = d.vec4f(1e4, 0, 1e4, 0);
                    for (let neighbor = 0; neighbor < 9; neighbor += 1) {
                        const index = d.f32(neighbor);
                        const offset = d.vec2f(index - std.floor(index / 3) * 3 - 1, std.floor(index / 3) - 1).mul(ShaderInputs.step());
                        const neighborPixel = std.clamp(ShaderInputs.position.$.add(offset), d.vec2f(0.5), ShaderInputs.extent().sub(0.5));
                        const found = ShaderInputs.previous.at(neighborPixel.div(ShaderInputs.extent()), 0).add(neighborPixel.sub(ShaderInputs.position.$).xyxy);
                        near = d.vec4f(std.select(near.xy, found.xy, std.dot(found.xy, found.xy) < std.dot(near.xy, near.xy)), std.select(near.zw, found.zw, std.dot(found.zw, found.zw) < std.dot(near.zw, near.zw)));
                    }
                }
                return near;
            },
        },
    ],
    draw: (p, params) => {
        'use gpu';
        const texel = ShaderInputs.encoded(ShaderInputs.source(Domain.share(p), 0));
        const level = std.mix(texel.a, ShaderInputs.luminance(texel.rgb), params.luminance);
        const body = params.body * std.saturate((level - params.threshold) / std.max(std.fwidth(level), 1e-4) + 0.5);
        const near = ShaderInputs.passes[0].at(ShaderInputs.uv(d.vec2f()), 0);
        const unit = 1 / std.min(ShaderInputs.extent().x, ShaderInputs.extent().y);
        const out = std.length(near.xy) * unit;
        const within = std.length(near.zw) * unit;
        const covered = out < within;
        const far = std.select(out, within, covered) - unit * 0.5;
        const off = std.abs(std.fract(far / params.spacing - params.offset) - 0.5) * params.spacing;
        const line = 1 - std.smoothstep(params.width * 0.5 - unit, params.width * 0.5 + unit, off);
        const share = std.saturate(far / params.reach);
        return d.vec2f(std.max(line * (1 - share) * std.select(params.outside, params.inside, covered), body), share);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Contours };
