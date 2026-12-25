import { linearToSrgb, srgbToLinear } from '@typegpu/color';
import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Program } from '#/shaders/program.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Picture = Program.color({
    params: { exposure: 0, contrast: 1, pivot: 0.18, saturation: 1, invert: 0 },
    draw: (p, params) => {
        'use gpu';
        const texel = ShaderInputs.source(Domain.share(p), 0);
        const color = texel.rgb.div(std.max(texel.a, 1e-4)).mul(std.exp2(params.exposure));
        const steep = std.pow(std.max(color, d.vec3f()).div(params.pivot), d.vec3f(params.contrast)).mul(params.pivot);
        const graded = std.max(std.mix(d.vec3f(ShaderInputs.luminance(steep)), steep, params.saturation), d.vec3f());
        const opposite = srgbToLinear(std.saturate(linearToSrgb(graded).mul(-1).add(1)));
        return d.vec4f(std.mix(graded, opposite, params.invert).mul(texel.a), texel.a);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Picture };
