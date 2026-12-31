import '@rasm/web-effects/styles/effects.css';
import '@rasm/web-motion/styles/properties.css';
import { Paint } from '@rasm/web-effects/paint';
import { Aurora } from '@rasm/web-effects/programs/aurora';
import { Blobs } from '@rasm/web-effects/programs/blobs';
import { Cells } from '@rasm/web-effects/programs/cells';
import { ColorPoints } from '@rasm/web-effects/programs/color-points';
import { Contours } from '@rasm/web-effects/programs/contours';
import { Dissolve } from '@rasm/web-effects/programs/dissolve';
import { Lattice } from '@rasm/web-effects/programs/lattice';
import { Noise } from '@rasm/web-effects/programs/noise';
import { Picture } from '@rasm/web-effects/programs/picture';
import { Rays } from '@rasm/web-effects/programs/rays';
import { Ridges } from '@rasm/web-effects/programs/ridges';
import { Rings } from '@rasm/web-effects/programs/rings';
import { Ripples } from '@rasm/web-effects/programs/ripples';
import { Threads } from '@rasm/web-effects/programs/threads';
import { Truchet } from '@rasm/web-effects/programs/truchet';
import { Waves } from '@rasm/web-effects/programs/waves';
import { RenderingContext } from '@rasm/web-effects/rendering-context';
import { Shader } from '@rasm/web-effects/shader';
import { PointerPosition } from '@rasm/web-motion/gestures/pointer-position';
import { Presses } from '@rasm/web-motion/gestures/presses';
import { Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Signals = Mount.makeStream('Signals', {}, (node: HTMLElement) => Stream.merge(PointerPosition.stream(node, {}), Presses.stream(node, {})));

const Backdrop = Html.component({ name: 'Shader', props: Schema.Struct({ look: Shader, pictures: Schema.Array(Schema.String) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.section
            .style({ display: 'grid', placeItems: 'center', blockSize: '16rem', color: 'var(--color-neutral-text)' })
            .onMount(Signals())
            .children(h.a.attr('href', '#read').children('Harbour Library'), Shader.view(h, h.props.look, ...h.props.pictures.map((src) => h.img.attrs({ src, alt: '' })))),
});

const clear = [[{ color: 'accent-fill', alpha: 0 }, { color: 'accent-fill' }]] as const;
const night = [[{ color: 'canvas' }, { color: 'accent-fill' }, { color: 'neutral-text' }]] as const;

const pair = [
    [{ color: 'canvas' }, { color: 'accent-fill' }, { color: 'neutral-text' }],
    [{ color: 'canvas' }, { color: 'success-fill' }, { color: 'neutral-text' }],
] as const;

const fallback = [Paint.Linear({ angle: 180, stops: [{ color: 'canvas' }, { color: 'accent-tint' }] })] as const;

const drawing = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='320' height='240'><linearGradient id='g'><stop stop-color='#000'/><stop offset='1' stop-color='#fff'/></linearGradient><rect width='320' height='240' fill='url(#g)'/><circle cx='160' cy='120' r='70' fill='#fff'/></svg>")}`;
const scene = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='320' height='240'><rect width='320' height='240' fill='#1c3f5e'/><circle cx='230' cy='80' r='34' fill='#f3c969'/><path d='M0 190Q90 120 170 180T320 160V240H0Z' fill='#0d2233'/></svg>")}`;
const shape = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='640' height='256'><circle cx='270' cy='128' r='44'/><rect x='300' y='110' width='90' height='36' rx='18'/></svg>")}`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const { layer } = RenderingContext;

const ShaderCases = Case.make(Backdrop, {
    drift: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: night, fallback, params: { octaves: 2, evolution: 0.16, contrast: 1.9 }, domain: { warp: 1.6, warpScale: 0.6 } }) }, layer },
    heightLines: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: clear, fallback, params: { octaves: 3, contrast: 1.4 }, toneMap: { levels: 12, line: 1.4 } }) }, layer },
    orderedScreen: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: night, fallback, params: { octaves: 4 }, toneMap: { size: 4, levels: 4, screen: 'ordered', order: 2 } }) }, layer },
    engravedLines: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: night, fallback, params: { octaves: 2 }, toneMap: { size: 6, angle: 46, screen: 'line' } }) }, layer },
    swell: { props: { pictures: [], look: Shader.make({ program: Waves, ramp: pair, fallback, params: { layers: 3, fan: 12, frequency: 4 } }) }, layer },
    bars: { props: { pictures: [], look: Shader.make({ program: Waves, ramp: pair, fallback, params: { angle: 40, frequency: 3, sharpness: 2, layers: 2, fan: 68 }, domain: { warp: 0.27 }, toneMap: { size: 14, gap: 0.16, roundness: 0.5 } }) }, layer },
    aurora: { props: { pictures: [], look: Shader.make({ program: Aurora, ramp: pair, fallback, toneMap: { halo: 0.35 } }) }, layer },
    rays: { props: { pictures: [], look: Shader.make({ program: Rays, ramp: clear, fallback, toneMap: { gain: 1.4 } }) }, layer },
    rings: { props: { pictures: [], look: Shader.make({ program: Rings, ramp: clear, fallback, toneMap: { gain: 1.3 } }) }, layer },
    sweep: { props: { pictures: [], look: Shader.make({ program: Rings, ramp: clear, fallback, params: { spacing: 0.11, count: 4, glow: 0.9, speed: 0, falloff: 0.4, sweep: 1, spin: 0.1 }, toneMap: { gain: 1.4 } }) }, layer },
    flickeringTiles: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { size: 0.4, flicker: 1, rate: 1.2 }, domain: { pitch: 10, scale: 1 }, toneMap: { gain: 0.6 } }) }, layer },
    hexagons: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { sides: 6, tiles: 0, lines: 0.04, velocity: [0.1, 0.1] } }) }, layer },
    depthOfDots: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: pair, fallback, params: { dots: 1, tiles: 0, size: 0.07, softness: 0.4, jitter: 1, density: 0.45, flicker: 0.7, rate: 1, layers: 5, depth: 0.55, velocity: [0.05, 0.02] }, domain: { scale: 7 }, toneMap: { halo: 0.8 } }) }, layer },
    floor: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { tiles: 0, lines: 0.03, velocity: [0, -0.6] }, domain: { scale: 5, tilt: [68, 0], center: [0.5, 0.65] } }) }, layer },
    threads: { props: { pictures: [], look: Shader.make({ program: Threads, ramp: pair, fallback }) }, layer },
    orb: { props: { pictures: [], look: Shader.make({ program: Blobs, ramp: night, fallback }) }, layer },
    mergingBlobs: { props: { pictures: [], look: Shader.make({ program: Blobs, ramp: night, fallback, params: { count: 7, radius: 0.13, variation: 0.5, orbit: 0.3, blend: 0.16, fill: 0.55, rim: 0.6, shade: 0.6, glow: 0.35 } }) }, layer },
    cells: { props: { pictures: [], look: Shader.make({ program: Cells, ramp: pair, fallback }) }, layer },
    crackedLines: { props: { pictures: [], look: Shader.make({ program: Cells, ramp: clear, fallback, params: { body: 0, lines: 1, edge: 0.02 } }) }, layer },
    ridges: { props: { pictures: [], look: Shader.make({ program: Ridges, ramp: [[{ color: 'accent-fill' }, { color: 'accent-tint' }, { color: 'canvas' }]], fallback }) }, layer },
    truchet: { props: { pictures: [], look: Shader.make({ program: Truchet, ramp: clear, fallback }) }, layer },
    litByPointer: {
        props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { dots: 1, tiles: 0, size: 0.3 }, domain: { pitch: 16, scale: 1 }, toneMap: { gain: 0.3 }, influence: { light: 4, push: 0.4, radius: 0.35, duration: 0.6, bounce: 0.5, life: 0.4, ringPush: 0.05, ringLight: 3 } }) },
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
                    position: [
                        { follows: 'pointer-x', from: 0, to: 1 },
                        { follows: 'pointer-y', from: 0, to: 1 },
                    ],
                    force: 0.3,
                },
            }),
        },
        layer,
    },
    ripplesAlongLine: { props: { pictures: [], look: Shader.make({ program: Ripples, ramp: [[{ color: 'accent-fill' }, { color: 'accent-fill', alpha: 0 }, { color: 'success-fill' }]], fallback, params: { position: [{ follows: 'phase', from: 0.1, to: 0.9 }, 0.5], force: 0.3 }, phase: 'alternate' }) }, layer },
    halftonePicture: { props: { pictures: [drawing], look: Shader.make({ program: Picture, ramp: night, fallback, toneMap: { gradientMap: 1, size: 8, angle: 15, screen: 'dot' } }) }, layer },
    pointsOfColor: {
        props: {
            pictures: [],
            look: Shader.make({
                program: ColorPoints,
                ramp: [[{ color: 'canvas' }, { color: 'accent-fill' }, { color: 'success-fill' }, { color: 'accent-tint' }]],
                fallback,
                domain: { warp: 0.3, warpScale: 1.4, warpSpeed: 0.12 },
                records: [{ position: [0.1, 0.2], drift: [0.1, 0.1] }, { position: [0.9, 0.15], drift: [0.15, 0.1] }, { position: [0.8, 0.85], drift: [0.1, 0.2], weight: 0.8 }, { position: [0.2, 0.8] }],
            }),
        },
        layer,
    },
    distanceLines: { props: { pictures: [shape], look: Shader.make({ program: Contours, ramp: clear, fallback, params: { body: 1, reach: 0.5, offset: { follows: 'phase', from: 0, to: 1 } }, phase: 'infinite' }) }, layer },
    dissolvingPictures: { props: { pictures: [drawing, scene], look: Shader.make({ program: Dissolve, ramp: [[{ color: 'accent-fill' }]], fallback, params: { progress: { follows: 'phase', from: 0, to: 1 } }, phase: 'alternate' }) }, layer },
    litRelief: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: night, fallback, params: { octaves: 3 }, domain: { warp: 0.6 }, toneMap: { relief: 0.4, shine: 0.6, gain: 0.7 } }) }, layer },
    swellingDots: { props: { pictures: [], look: Shader.make({ program: Noise, ramp: clear, fallback, params: { octaves: 2, contrast: 2.4 }, toneMap: { size: 10, swell: 1, roundness: 1, gap: 0.1, toe: 0.2 } }) }, layer },
    halfArrived: { props: { pictures: [], look: Shader.make({ program: Waves, ramp: pair, fallback, params: { frequency: 4 }, toneMap: { size: 8, gap: 0.2, front: 0.5, frontScatter: 0.2, frontLight: 0.8 } }) }, layer },
    funnel: { props: { pictures: [], look: Shader.make({ program: Lattice, ramp: clear, fallback, params: { tiles: 0, lines: 0.06, velocity: [0, -0.4] }, domain: { polar: 1, scale: 16, twist: 0.2 } }) }, layer },
    screenOverPicture: { props: { pictures: [scene], look: Shader.make({ program: Picture, fallback, over: [Shader.layer({ program: Lattice, ramp: clear, params: { tiles: 0, lines: 0.04 }, domain: { pitch: 24, scale: 1 } })] }) }, layer },
    dissolvedHalfway: { props: { pictures: [drawing, scene], look: Shader.make({ program: Dissolve, ramp: [[{ color: 'accent-fill' }]], fallback, params: { progress: 0.5, direction: [1, 0], scatter: 0.3 } }) }, layer },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShaderCases };
