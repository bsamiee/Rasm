import { assert, it } from '@effect/vitest';
import { IconFamily } from '@rasm/iconography/family';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { Effect, Record } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const SIZE = 64;
const DRAWINGS = {
    'class-on-root': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" class="a"><style>.a{fill:#c00}</style><path d="M2 2H12V22H2Z"/></svg>',
    'type-of-root': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>svg{fill:#0a0}svg>path{stroke:#00c}</style><path d="M4 4H20V12H4Z"/></svg>',
    'root-pseudo-class': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>:root{fill:#088}#g{fill:#fff}</style><path d="M2 2H22V22H2Z"/><path id="g" d="M8 8H16V16H8Z"/></svg>',
    'id-of-root': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" id="root"><style>#root{fill:#a0a}#root .a{fill:#fa0}</style><path d="M2 2H10V10H2Z"/><path class="a" d="M12 12H22V22H12Z"/></svg>',
    'gradient-in-style': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>.a{fill:url(#g)}.b{stop-color:#00f}</style><defs><linearGradient id="g"><stop stop-color="#f00"/><stop class="b" offset="1"/></linearGradient></defs><path class="a" d="M2 2H22V22H2Z"/></svg>',
    'gradient-in-attribute': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><linearGradient id="g"><stop stop-color="#0f0"/><stop offset="1"/></linearGradient><clipPath id="c"><circle cx="12" cy="12" r="9"/></clipPath><path fill="url(#g)" clip-path="url(#c)" d="M2 2H22V22H2Z"/></svg>',
    'part-drawn-twice': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>.a path{fill:#08f}.b{stroke:#000}</style><g id="part" class="a"><path class="b" d="M2 2H10V10H2Z"/></g><use href="#part" x="11" y="11"/></svg>',
    'attribute-selector': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><g><style>[data-tone="accent"]{fill:#e0e}path:not(.a,[data-tone]){fill:#777}</style><path data-tone="accent" d="M2 2H12V12H2Z"/><path d="M12 12H22V22H12Z"/></g></svg>',
    'animation-held-half-way': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>@keyframes move{from{transform:none}to{transform:translate(12px,12px)}}.a{animation:move 2s linear -1s paused both}</style><path class="a" d="M2 2H10V10H2Z"/></svg>',
    'animation-of-one-name': '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>@keyframes move{0%{fill:#f00}100%{fill:#00f}}.a{animation:move 2s linear -1s paused both}</style><path class="a" d="M2 2H22V22H2Z"/></svg>',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixelsOf = Effect.fnUntraced(function* (svg: string) {
    const image = new Image(SIZE, SIZE);
    image.src = `data:image/svg+xml,${encodeURIComponent(svg)}`;
    yield* Effect.promise(() => image.decode());
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(SIZE, SIZE).getContext('2d'));
    context.drawImage(image, 0, 0, SIZE, SIZE);
    return new Uint32Array(context.getImageData(0, 0, SIZE, SIZE).data.buffer);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(Record.toEntries(DRAWINGS))(
    'draws %s from a sheet of all icons as from its own file',
    Effect.fnUntraced(function* ([name, svg]) {
        const icons = yield* Effect.all(Record.map(DRAWINGS, (source) => Effect.map(Master.parse(source), (master) => IconFamily.of(master))));
        const sheet = yield* SpriteSheet.build(icons, { prefix: 'icon-' });
        const [alone, placed] = yield* Effect.all([pixelsOf(svg), pixelsOf(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">${sheet.svg}<use href="${sheet.symbols[name]?.href}" width="24" height="24"/></svg>`)]);
        assert.isTrue(alone.some((pixel) => pixel !== 0));
        assert.strictEqual(alone.filter((pixel, index) => pixel !== placed[index]).length, 0);
    }),
);
