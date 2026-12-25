import { d, std } from 'typegpu';
import { Program } from '#/shaders/program.gpu';
import { Random } from '#/shaders/random.gpu';
import { Site } from '#/shaders/site.gpu';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Strands = Program.field({
    params: { count: 18, spread: 0.7, taper: 0.8, amplitude: 0.22, frequency: 1.4, phase: 3, speed: 0.12, width: 0.0022, halo: 0.16, reach: 4 },
    draw: (p, params) => {
        'use gpu';
        let light = d.f32(0);
        let tint = d.f32(0);
        const pinch = std.mix(1, std.smoothstep(0, 0.8, std.abs(p.x)), params.taper);
        const width = std.max(params.width, Site.footprint(p) * 0.75);
        for (let strand = 0; strand < 32; strand += 1) {
            const share = (d.f32(strand) + 0.5) / params.count;
            const height = (share - 0.5) * params.spread * pinch + params.amplitude * Random.gradient(d.vec3f(p.x * params.frequency, share * params.phase, Site.time() * params.speed));
            const off = std.abs(p.y - height) / width;
            const glow = (std.exp(-off * off) + params.halo / (1 + (off * off) / (params.reach * params.reach))) * std.step(share, 1);
            tint = std.select(tint, share, glow > light);
            light = std.max(light, glow) + std.min(light, glow) * 0.35;
        }
        return d.vec2f(light, tint);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Strands };
