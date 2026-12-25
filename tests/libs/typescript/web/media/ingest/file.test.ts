import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { ingestFile } from '@rasm/web-media/ingest/file';
import { Rendition } from '@rasm/web-media/rendition';
import { Duration, Effect, Option } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 4, maximum: 8 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jpeg' }] }), peakCount: 4 } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { signal: 'signed PCM frames, scaled to the loudest', samples: [0, 8192, -32_768, 0, 16_384, -8192, 0, 0], peaks: [64, 255, 128, 0] },
    { signal: 'silence', samples: [0, 0, 0, 0, 0, 0, 0, 0], peaks: [0, 0, 0, 0] },
])(
    'measures duration, type and bucket peaks of $signal',
    Effect.fnUntraced(function* ({ samples, peaks }) {
        const pcm = Int16Array.from(samples);
        const { asset, encoded } = yield* ingestFile(
            new File(['RIFF', Uint32Array.of(36 + pcm.byteLength), 'WAVEfmt ', Uint32Array.of(16), Uint16Array.of(1, 1), Uint32Array.of(8000, 8000 * pcm.BYTES_PER_ELEMENT), Uint16Array.of(pcm.BYTES_PER_ELEMENT, 16), 'data', Uint32Array.of(pcm.byteLength), pcm], 'levels.wav', { type: 'audio/wav' }),
            options,
        );
        const audio = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.audio));

        expect([Duration.toMillis(audio.duration), audio.type, [...audio.peaks], encoded]).toStrictEqual([1, 'audio/wav', peaks, []]);
    }),
);

it.effect.each([
    { name: 'sheet.pdf', type: 'application/pdf', reason: 'Unsupported' },
    { name: 'broken.wav', type: 'audio/wav', reason: 'Unreadable' },
])(
    'refuses $name as $reason',
    Effect.fnUntraced(function* ({ name, type, reason }) {
        expect(yield* Effect.flip(ingestFile(new File(['not media'], name, { type }), options))).toMatchObject({ subject: name, reason: { _tag: reason } });
    }),
);
