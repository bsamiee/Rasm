import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Verse } from '@rasm/typography/composition/verse';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Effect, Layer, Option, Struct } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeParagraph = (text: string, face: Face) => Paragraph.of(text, ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size: 16, language: Option.some('en') }), font: FontStack.of([face]) })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Verse', (methods) => {
    methods.effect(
        'falls back from Columns to Staggered hemistich rows when measure is narrow',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const h1 = yield* makeParagraph('First hemistich', inter);
            const h2 = yield* makeParagraph('Second hemistich', inter);
            const verseSettings = [Verse.Setting.cases.Columns.make({ gap: 20 }), Verse.Setting.cases.Staggered.make({ indent: 24 })] as const;
            const wideVerse = Verse.of([h1, h2], 400, verseSettings);
            const narrowVerse = Verse.of([h1, h2], 180, verseSettings);
            assert.deepStrictEqual(wideVerse.hemistichs.map(Struct.get('row')), [0, 0]);
            assert.deepStrictEqual(narrowVerse.hemistichs.map(Struct.get('row')), [0, 1]);
        }),
    );
});
