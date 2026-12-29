import { d } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Noise = program({
    params: { octaves: 5, gain: 0.5, lacunarity: 2, ridge: 0, evolution: 0.1, contrast: 1.6, bias: 0, drift: [0.02, 0.01] },
    moves: ['evolution', 'drift'],
    domain: { scale: 3 },
    quality: 0.6,
    field: (p, params) => {
        'use gpu';
        const point = d.vec3f(p.add(params.drift.mul(ShaderInputs.frame.$.time)), ShaderInputs.frame.$.time * params.evolution);
        const height = Random.fractalNoise(point, params.octaves, params.gain, params.lacunarity, params.ridge);
        return d.vec2f((height - 0.5) * params.contrast + 0.5 + params.bias, 0.5 + 0.5 * Random.gradientNoise(point.mul(0.5).add(19.2)));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Noise };
