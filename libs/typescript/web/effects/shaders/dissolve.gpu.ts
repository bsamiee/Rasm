import { d, std } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { Front } from '#/shaders/front.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Dissolve = Program.color({
    params: { progress: 0, softness: 0.06, frequency: 5, octaves: 4, scatter: 1, origin: [0.5, 0.5], direction: [0, 0], burn: 0.7, burnWidth: 0.05 },
    draw: (p, params) => {
        'use gpu';
        const uv = Domain.share(p);
        const order = Front.order(d.vec2f(uv.x, 1 - uv.y), params.origin, params.direction, Random.fractalNoise(d.vec3f(p.mul(params.frequency), 0), params.octaves, 0.5, 2, 0), params.scatter);
        const coverage = Front.coverage(order, params.progress, params.softness);
        const pictureColor = std.mix(ShaderInputs.pictures[0](uv, 0), ShaderInputs.pictures[1](uv, 0), coverage);
        const light = ShaderInputs.linear(ShaderInputs.rampColor(coverage, 0)).mul(params.burn * Front.crest(order, params.progress, params.softness, params.burnWidth));
        return pictureColor.mul(1 - light.a).add(light);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dissolve };
