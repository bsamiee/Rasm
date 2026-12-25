import { d } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Noise = Program.field({
    params: { octaves: 5, gain: 0.5, lacunarity: 2, ridge: 0, evolution: 0.1, contrast: 1.6, bias: 0, drift: [0.02, 0.01] },
    moves: ['evolution', 'drift'],
    domain: { scale: 3 },
    quality: 0.6,
    draw: (p, params) => {
        'use gpu';
        const at = d.vec3f(p.add(params.drift.mul(Site.time())), Site.time() * params.evolution);
        const height = Random.fractal(at, params.octaves, params.gain, params.lacunarity, params.ridge);
        return d.vec2f((height - 0.5) * params.contrast + 0.5 + params.bias, 0.5 + 0.5 * Random.gradient(at.mul(0.5).add(19.2)));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Noise };
