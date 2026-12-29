import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Contours = program({
    params: { threshold: 0.5, luminance: 0, spacing: 0.05, width: 0.006, offset: 0, reach: 0.4, outside: 1, inside: 0, body: 0 },
    passes: [
        {
            steps: 'halving',
            draw: (p, params) => {
                'use gpu';
                const texel = ShaderInputs.encoded(ShaderInputs.source(Domain.share(p)));
                const covered = std.mix(texel.a, ShaderInputs.luminance(texel.rgb), params.luminance) > params.threshold;
                let near = std.select(d.vec4f(1e4, 0, 0, 0), d.vec4f(0, 0, 1e4, 0), covered);
                if (ShaderInputs.frame.$.step > 0) {
                    near = d.vec4f(1e4, 0, 1e4, 0);
                    for (let neighbor = 0; neighbor < 9; neighbor += 1) {
                        const index = d.f32(neighbor);
                        const offset = d.vec2f(index - std.floor(index / 3) * 3 - 1, std.floor(index / 3) - 1).mul(ShaderInputs.frame.$.step);
                        const neighborPixel = std.clamp(ShaderInputs.position.$.add(offset), d.vec2f(0.5), ShaderInputs.frame.$.extent.sub(0.5));
                        const candidate = ShaderInputs.previous.sampleLevel(neighborPixel.div(ShaderInputs.frame.$.extent)).add(neighborPixel.sub(ShaderInputs.position.$).xyxy);
                        near = d.vec4f(std.select(near.xy, candidate.xy, std.dot(candidate.xy, candidate.xy) < std.dot(near.xy, near.xy)), std.select(near.zw, candidate.zw, std.dot(candidate.zw, candidate.zw) < std.dot(near.zw, near.zw)));
                    }
                }
                return near;
            },
        },
    ],
    field: (p, params) => {
        'use gpu';
        const texel = ShaderInputs.encoded(ShaderInputs.source(Domain.share(p)));
        const level = std.mix(texel.a, ShaderInputs.luminance(texel.rgb), params.luminance);
        const body = params.body * std.saturate((level - params.threshold) / std.max(std.fwidth(level), 1e-4) + 0.5);
        const near = ShaderInputs.passes[0].sampleLevel(ShaderInputs.uv());
        const unit = 1 / std.min(ShaderInputs.frame.$.extent.x, ShaderInputs.frame.$.extent.y);
        const outsideDistance = std.length(near.xy) * unit;
        const insideDistance = std.length(near.zw) * unit;
        const covered = outsideDistance < insideDistance;
        const far = std.select(outsideDistance, insideDistance, covered) - unit * 0.5;
        const off = std.abs(std.fract(far / params.spacing - params.offset) - 0.5) * params.spacing;
        const line = 1 - std.smoothstep(params.width * 0.5 - unit, params.width * 0.5 + unit, off);
        const share = std.saturate(far / params.reach);
        return d.vec2f(std.max(line * (1 - share) * std.select(params.outside, params.inside, covered), body), share);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Contours };
