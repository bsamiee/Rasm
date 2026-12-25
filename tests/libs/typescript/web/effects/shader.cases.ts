import '@rasm/web-effects/styles/effects.css';
import '@rasm/web-motion/styles/signal.css';
import { Paint } from '@rasm/web-effects/paint';
import { Blobs } from '@rasm/web-effects/programs/blobs';
import { Cells } from '@rasm/web-effects/programs/cells';
import { ColorPoints } from '@rasm/web-effects/programs/color-points';
import { Contours } from '@rasm/web-effects/programs/contours';
import { Curtain } from '@rasm/web-effects/programs/curtain';
import { Dissolve } from '@rasm/web-effects/programs/dissolve';
import { Lattice } from '@rasm/web-effects/programs/lattice';
import { Noise } from '@rasm/web-effects/programs/noise';
import { Picture } from '@rasm/web-effects/programs/picture';
import { Rays } from '@rasm/web-effects/programs/rays';
import { Ridges } from '@rasm/web-effects/programs/ridges';
import { Rings } from '@rasm/web-effects/programs/rings';
import { Ripples } from '@rasm/web-effects/programs/ripples';
import { Strands } from '@rasm/web-effects/programs/strands';
import { Trail } from '@rasm/web-effects/programs/trail';
import { Truchet } from '@rasm/web-effects/programs/truchet';
import { Waves } from '@rasm/web-effects/programs/waves';
import { RenderingContext } from '@rasm/web-effects/rendering-context';
import { Shader } from '@rasm/web-effects/shader';
import { PointerPosition } from '@rasm/web-motion/gestures/pointer-position';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Backdrop = Html.component({ name: 'Shader', props: Schema.Struct({ look: Shader, pictures: Schema.Array(Schema.String) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.section
            .style({ display: 'grid', placeItems: 'center', blockSize: '16rem', color: 'var(--color-neutral-text)' })
            .onMount(PointerPosition())
            .children(h.a.attr('href', '#read').children('Harbour Library'), Shader.view(h, h.props.look, ...h.props.pictures.map((src) => h.img.attrs({ src, alt: '' })))),
});

const night = [[{ color: 'canvas' }, { color: 'accent-fill' }, { color: 'neutral-text' }]] as const;
const pair = [
    [{ color: 'canvas' }, { color: 'accent-fill' }, { color: 'neutral-text' }],
    [{ color: 'canvas' }, { color: 'success-fill' }, { color: 'neutral-text' }],
] as const;
const clear = [[{ color: 'accent-fill', alpha: 0 }, { color: 'accent-fill' }]] as const;
const fallback = [Paint.Linear({ angle: 180, stops: [{ color: 'canvas' }, { color: 'accent-tint' }] })] as const;
const drawing = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='320' height='240'><linearGradient id='g'><stop stop-color='#000'/><stop offset='1' stop-color='#fff'/></linearGradient><rect width='320' height='240' fill='url(#g)'/><circle cx='160' cy='120' r='70' fill='#fff'/></svg>")}`;
const scene = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='320' height='240'><rect width='320' height='240' fill='#1c3f5e'/><circle cx='230' cy='80' r='34' fill='#f3c969'/><path d='M0 190Q90 120 170 180T320 160V240H0Z' fill='#0d2233'/></svg>")}`;
const shape = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='640' height='256'><circle cx='270' cy='128' r='44'/><rect x='300' y='110' width='90' height='36' rx='18'/></svg>")}`;
const { layer } = RenderingContext;

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShaderCases = Case.make(Backdrop, {
    drift: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: night, fallback, params: { octaves: 2, warp: 1.6, evolution: 0.16, contrast: 1.9 } }) }, layer },
    heightLines: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: clear, fallback, params: { octaves: 3, contrast: 1.4 }, toneMap: { levels: 12, line: 1.4 } }) }, layer },
    orderedScreen: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: night, fallback, params: { octaves: 4 }, toneMap: { size: 4, levels: 4, screen: 'ordered', order: 2 } }) }, layer },
    engravedLines: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: night, fallback, params: { octaves: 2 }, toneMap: { size: 6, angle: 46, screen: 'line' } }) }, layer },
    swell: { props: { pictures: [], look: Shader.make({ program: Waves, ramp: pair, fallback, params: { layers: 3, fan: 12, frequency: 4 } }) }, layer },
    bars: { props: { pictures: [], look: Shader.make({ program: Waves, ramp: pair, fallback, params: { angle: 40, frequency: 3, sharpness: 2, warp: 0.8, layers: 2, fan: 68 }, toneMap: { size: 14, gap: 0.16, roundness: 0.5 } }) }, layer },
    curtain: { props: { pictures: [], look: Shader.make({ program: Curtain, ramp: pair, fallback, toneMap: { halo: 0.35 } }) }, layer },
    rays: { props: { pictures: [], look: Shader.make({ program: Rays, ramp: clear, fallback, toneMap: { gain: 1.4 } }) }, layer },
    rings: { props: { pictures: [], look: Shader.make({ program: Rings, ramp: clear, fallback, toneMap: { gain: 1.3 } }) }, layer },
    sweep: { props: { pictures: [], look: Shader.make({ program: Rings, ramp: clear, fallback, params: { spacing: 0.11, count: 4, glow: 0.9, speed: 0, falloff: 0.4, sweep: 1, spin: 0.1 }, toneMap: { gain: 1.4 } }) }, layer },
    flickeringTiles: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { size: 0.4, flicker: 1, rate: 1.2 }, domain: { pitch: 10, scale: 1 }, toneMap: { gain: 0.6 } }) }, layer },
    hexagons: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { sides: 6, tiles: 0, lines: 0.04, velocity: [0.1, 0.1] } }) }, layer },
    depthOfDots: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: pair, fallback, params: { dots: 1, tiles: 0, size: 0.07, softness: 0.4, jitter: 1, density: 0.45, flicker: 0.7, rate: 1, layers: 5, depth: 0.55, velocity: [0.05, 0.02] }, domain: { scale: 7 }, toneMap: { halo: 0.8 } }) }, layer },
    floor: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { tiles: 0, lines: 0.03, velocity: [0, -0.6] }, domain: { scale: 5, tilt: 68, center: [0.5, 0.35] } }) }, layer },
    strands: { props: { pictures: [], look: Shader.make({ program: Strands, ramp: pair, fallback }) }, layer },
    orb: { props: { pictures: [], look: Shader.make({ program: Blobs, ramp: night, fallback }) }, layer },
    mergingBlobs: { props: { pictures: [], look: Shader.make({ program: Blobs, ramp: night, fallback, params: { count: 7, radius: 0.13, variation: 0.5, orbit: 0.3, blend: 0.16, fill: 0.55, rim: 0.6, shade: 0.6, glow: 0.35 } }) }, layer },
    cells: { props: { pictures: [], look: Shader.make({ program: Cells, ramp: pair, fallback }) }, layer },
    crackedLines: { props: { pictures: [], look: Shader.make({ program: Cells, ramp: clear, fallback, params: { body: 0, lines: 1, edge: 0.02 } }) }, layer },
    ridges: { props: { pictures: [], look: Shader.make({ program: Ridges, ramp: [[{ color: 'accent-fill' }, { color: 'accent-tint' }, { color: 'canvas' }]], fallback }) }, layer },
    truchet: { props: { pictures: [], look: Shader.make({ program: Truchet, ramp: clear, fallback }) }, layer },
    pointerTrail: {
        props: {
            pictures: [],
            look: Shader.make({
                program: Trail,
                ramp: clear,
                fallback,
                params: {
                    at: [
                        { follows: 'pointer-x', from: -0.5, to: 0.5 },
                        { follows: 'pointer-y', from: 0.5, to: -0.5 },
                    ],
                },
            }),
        },
        layer,
    },
    pointerRipples: {
        props: {
            pictures: [],
            look: Shader.make({
                program: Ripples,
                ramp: [[{ color: 'accent-fill' }, { color: 'accent-fill', alpha: 0 }, { color: 'success-fill' }]],
                fallback,
                params: {
                    at: [
                        { follows: 'pointer-x', from: -0.5, to: 0.5 },
                        { follows: 'pointer-y', from: 0.5, to: -0.5 },
                    ],
                    force: 0.3,
                },
            }),
        },
        layer,
    },
    ripplesAlongLine: { props: { pictures: [], look: Shader.make({ program: Ripples, ramp: [[{ color: 'accent-fill' }, { color: 'accent-fill', alpha: 0 }, { color: 'success-fill' }]], fallback, params: { at: [{ follows: 'phase', from: -0.6, to: 0.6 }, 0], force: 0.3 }, phase: 'alternate' }) }, layer },
    halftonePicture: { props: { pictures: [drawing], look: Shader.make({ program: Picture, ramp: night, fallback, speed: 0, toneMap: { size: 8, angle: 15, screen: 'dot' } }) }, layer },
    pointsOfColor: {
        props: {
            pictures: [],
            look: Shader.make({
                program: ColorPoints,
                ramp: [[{ color: 'canvas' }, { color: 'accent-fill' }, { color: 'success-fill' }, { color: 'accent-tint' }]],
                fallback,
                params: { warp: 0.3 },
                records: [{ at: [-0.6, 0.3], drift: [0.1, 0.1] }, { at: [0.5, 0.35], drift: [0.15, 0.1] }, { at: [0.4, -0.35], drift: [0.1, 0.2], weight: 0.8 }, { at: [-0.4, -0.3] }],
            }),
        },
        layer,
    },
    distanceLines: { props: { pictures: [shape], look: Shader.make({ program: Contours, ramp: clear, fallback, params: { body: 1, reach: 0.5, offset: { follows: 'phase', from: 0, to: 1 } }, phase: 'infinite' }) }, layer },
    dissolvingPictures: { props: { pictures: [drawing, scene], look: Shader.make({ program: Dissolve, ramp: [[{ color: 'accent-fill' }]], fallback, params: { progress: { follows: 'phase', from: 0, to: 1 } }, phase: 'alternate' }) }, layer },
    dissolvedHalfway: { props: { pictures: [drawing, scene], look: Shader.make({ program: Dissolve, ramp: [[{ color: 'accent-fill' }]], fallback, params: { progress: 0.5, sweep: [1, 0] } }) }, layer },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShaderCases };
