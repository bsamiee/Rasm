import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Picture = Program.field({
    params: { contrast: 1, exposure: 0, invert: 0 },
    draw: (_p, params) => {
        'use gpu';
        const texel = Site.pictures[0](Site.uv(d.vec2f()), 0);
        const luma = std.dot(texel.rgb, d.vec3f(0.2126, 0.7152, 0.0722));
        const bright = (luma - 0.5) * params.contrast + 0.5 + params.exposure;
        return d.vec2f(std.mix(bright, 1 - bright, params.invert) * texel.a, std.length(texel.rgb.sub(luma)));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Picture };
