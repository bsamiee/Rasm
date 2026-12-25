import { d, std } from 'typegpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hash = (cell: d.v3f) => {
    'use gpu';
    let v = d.vec3u(d.vec3i(cell)).mul(1_664_525).add(1_013_904_223);
    v = d.vec3u(v.x + v.y * v.z, v.y, v.z);
    v = d.vec3u(v.x, v.y + v.z * v.x, v.z);
    v = d.vec3u(v.x, v.y, v.z + v.x * v.y);
    v = d.vec3u(v.x ^ (v.x >>> d.u32(16)), v.y ^ (v.y >>> d.u32(16)), v.z ^ (v.z >>> d.u32(16)));
    v = d.vec3u(v.x + v.y * v.z, v.y, v.z);
    v = d.vec3u(v.x, v.y + v.z * v.x, v.z);
    v = d.vec3u(v.x, v.y, v.z + v.x * v.y);
    return d.vec3f(d.f32(v.x >>> d.u32(8)), d.f32(v.y >>> d.u32(8)), d.f32(v.z >>> d.u32(8))).div(2 ** 24);
};

const slope = (cell: d.v3f, from: d.v3f, corner: d.v3f) => {
    'use gpu';
    return std.dot(hash(cell.add(corner)).mul(2).sub(1), from.sub(corner));
};

const gradientNoise = (p: d.v3f) => {
    'use gpu';
    const cell = std.floor(p);
    const f = std.fract(p);
    const u = f
        .mul(f)
        .mul(f)
        .mul(f.mul(f.mul(6).sub(15)).add(10));
    const front = std.mix(std.mix(slope(cell, f, d.vec3f(0, 0, 0)), slope(cell, f, d.vec3f(1, 0, 0)), u.x), std.mix(slope(cell, f, d.vec3f(0, 1, 0)), slope(cell, f, d.vec3f(1, 1, 0)), u.x), u.y);
    const back = std.mix(std.mix(slope(cell, f, d.vec3f(0, 0, 1)), slope(cell, f, d.vec3f(1, 0, 1)), u.x), std.mix(slope(cell, f, d.vec3f(0, 1, 1)), slope(cell, f, d.vec3f(1, 1, 1)), u.x), u.y);
    return std.mix(front, back, u.z);
};

const Random = {
    hash,
    gradientNoise,
    fractalNoise: (p: d.v3f, octaves: number, gain: number, lacunarity: number, ridge: number) => {
        'use gpu';
        let sum = d.f32(0);
        let weight = d.f32(0);
        let amplitude = d.f32(1);
        let point = d.vec3f(p);
        for (let octave = 0; octave < d.i32(std.ceil(octaves)); octave += 1) {
            const share = amplitude * std.saturate(octaves - d.f32(octave));
            const height = gradientNoise(point);
            sum += share * std.mix(height * 0.8 + 0.5, 1 - std.abs(height) * 2, ridge);
            weight += share;
            amplitude *= gain;
            point = d
                .vec3f(point.x * 0.8 - point.y * 0.6, point.x * 0.6 + point.y * 0.8, point.z)
                .mul(lacunarity)
                .add(11.7);
        }
        return std.saturate(sum / weight);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Random };
