import { readFile } from 'node:fs/promises';
import { Face } from '@rasm/typography/font/face';
import { Effect, Layer, Record } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCES = {
    inter: new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')),
    serif: new URL(import.meta.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2')),
    naskh: new URL(import.meta.resolve('@fontsource-variable/noto-naskh-arabic/files/noto-naskh-arabic-arabic-wght-normal.woff2')),
    nastaliq: new URL(import.meta.resolve('@fontsource-variable/noto-nastaliq-urdu/files/noto-nastaliq-urdu-arabic-wght-normal.woff2')),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const TypographyCorpus = {
    latin: '“The architectural archive records detailed specifications for clerestory glazing, thermal bridges, and daylight studies. Office fit-outs require flexible furniture layouts and precise typographic hierarchy. AVATAR lettering and efficient floor plans illustrate the brief.” ',
    persian: 'مَعماریِ شَهری، نَظمِ فَضا و تَناسُبِ نور را در بَناهایِ فَرهَنگی بَررَسی می‌کند۔ خَطِ فارسی با حُروفِ پِیوَسته و کَشیده در طراحیِ نَشریاتِ تاریخی نَقشِ مُهِمّی دارد۔ ',
    mixed: 'Project Rasm 2026: مَعماریِ شَهری و تَناسُبِ نور، فَصلِ ۱۲۳۴. The revised drawings show the east elevation. نَشریاتِ فَرهَنگی، خَطِ فارسی و طراحیِ نُسخه‌ها. V2: office floor plan. ',
    text: (unit: string, length: number) => unit.repeat(Math.ceil(length / unit.length)).slice(0, length),
    read: Effect.fnUntraced(function* () {
        return yield* Effect.all(Record.map(SOURCES, (url) => Effect.promise(() => readFile(url))));
    }),
    open: (data: Record.ReadonlyRecord<keyof typeof SOURCES, Uint8Array>): Effect.Effect<Record.ReadonlyRecord<keyof typeof SOURCES, Face>, Effect.Error<ReturnType<typeof Face.open>>> => Effect.all(Record.map(data, (bytes) => Face.open(Face.Source.make({ data: bytes })))).pipe(Effect.provide(Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypographyCorpus };
