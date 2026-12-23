import { readFile } from 'node:fs/promises';
import { it } from '@effect/vitest';
import { createCanvas } from '@napi-rs/canvas';
import { MetadataEngine } from '@rasm/web-media/ingest/file-metadata';
import { parseMetadata, writeMetadata, type ExifTags } from '@uswriting/exiftool';
import { DateTime, Effect, Layer, Option, Schema } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const wasmUrl = new URL(import.meta.resolve('@6over3/zeroperl-ts/zeroperl.wasm'));
const fetchWasm = async () => new Response(new Uint8Array(await readFile(wasmUrl)));
const base = new URL('https://example.test/app/');
const metadata = Layer.effect(MetadataEngine, MetadataEngine.make(base)).pipe(
    Layer.provide(
        Layer.succeed(
            HttpClient.HttpClient,
            HttpClient.make((request, url) => Effect.promise(async () => HttpClientResponse.fromWeb(request, url.href === 'https://example.test/app/exiftool/zeroperl.wasm' ? await fetchWasm() : new Response(null, { status: 404 })))),
        ),
    ),
);
const tagged = Effect.fnUntraced(function* (name: string, tags: ExifTags) {
    const canvas = createCanvas(8, 6);
    const context = canvas.getContext('2d');
    context.fillStyle = '#9180ab';
    context.fillRect(0, 0, 8, 6);
    const file = new File([new Uint8Array(canvas.encodeSync('jpeg'))], name, { type: 'image/jpeg', lastModified: 1_745_000_000_000 });
    const written = yield* Effect.promise(() => writeMetadata(file, tags, { fetch: fetchWasm }));

    const data = yield* written.success ? Effect.succeed(written.data) : Effect.die(written.error);
    return new File([data], name, { type: file.type, lastModified: file.lastModified });
});

const readGps = (source: File) => Effect.promise(() => parseMetadata(source, { fetch: fetchWasm, args: ['-json', '-n', '-GPSLatitude', '-GPSLongitude', '-Copyright'] }));

// --- [TESTS] ---------------------------------------------------------------------------

it.live('normalizes EXIF zoned capture dates, prefers original over created, and retains complete camera identity', () =>
    Effect.gen(function* () {
        const file = yield* tagged('original.jpg', { DateTimeOriginal: '2024:04:13 15:42:07', OffsetTimeOriginal: '+03:30', CreateDate: '2021:01:02 01:02:03', OffsetTimeDigitized: '+00:00', Make: 'Nikon', Model: 'Z 8', LensModel: 'NIKKOR Z 24-70mm f/2.8 S', Creator: 'Architect', Copyright: 'Studio' });
        const engine = yield* MetadataEngine;
        const result = yield* engine.read(file);

        expect(result.camera).toStrictEqual({ make: 'Nikon', model: 'Z 8', lens: 'NIKKOR Z 24-70mm f/2.8 S' });
        expect(DateTime.formatIsoZoned(Option.getOrThrow(Option.fromUndefinedOr(result.captured)))).toBe('2024-04-13T15:42:07.000+03:30');
        expect([result.creator, result.copyright]).toStrictEqual(['Architect', 'Studio']);
    }).pipe(Effect.provide(metadata)),
);

it.live('serializes competing metadata requests without mixing their independently tagged files and omits incomplete camera pairs', () =>
    Effect.gen(function* () {
        const first = yield* tagged('first.jpg', { Make: 'Canon', Creator: 'First', CreateDate: '2024:01:02 03:04:05', OffsetTimeDigitized: '+00:00' });
        const second = yield* tagged('second.jpg', { Make: 'Fujifilm', Model: 'X-T5', Creator: 'Second' });
        const engine = yield* MetadataEngine;
        const [a, b] = yield* Effect.all([engine.read(first), engine.read(second)], { concurrency: 'unbounded' });

        expect([a.creator, a.camera, b.creator, b.camera]).toStrictEqual(['First', undefined, 'Second', { make: 'Fujifilm', model: 'X-T5' }]);
        expect(DateTime.formatIsoZoned(Option.getOrThrow(Option.fromUndefinedOr(a.captured)))).toBe('2024-01-02T03:04:05.000+00:00');
        expect(b.captured).toBeUndefined();
    }).pipe(Effect.provide(metadata)),
);

it.live('strips identifying GPS tags while keeping image file identity and ordinary photographic metadata', () =>
    Effect.gen(function* () {
        const file = yield* tagged('survey.jpg', { Make: 'Sony', Model: 'ILCE-7M4', Copyright: 'Studio', GPSLatitude: 30, GPSLatitudeRef: 'N', GPSLongitude: 97, GPSLongitudeRef: 'W' });
        const before = yield* readGps(file);
        const engine = yield* MetadataEngine;
        const stripped = yield* engine.strip(file);
        const after = yield* readGps(stripped);
        const tags = Schema.Struct({ GPSLatitude: Schema.optionalKey(Schema.Finite), GPSLongitude: Schema.optionalKey(Schema.Finite), Copyright: Schema.String }).pipe(Schema.Array, Schema.fromJsonString);

        expect(yield* Schema.decodeUnknownEffect(tags)(before.data)).toStrictEqual([{ GPSLatitude: 30, GPSLongitude: -97, Copyright: 'Studio' }]);
        expect(yield* Schema.decodeUnknownEffect(tags)(after.data)).toStrictEqual([{ Copyright: 'Studio' }]);
        expect([stripped.name, stripped.type, stripped.lastModified]).toStrictEqual([file.name, file.type, file.lastModified]);
        expect((yield* engine.read(stripped)).camera).toStrictEqual({ make: 'Sony', model: 'ILCE-7M4' });
    }).pipe(Effect.provide(metadata)),
);

it.live('refuses to strip a format ExifTool cannot write', () =>
    Effect.gen(function* () {
        const engine = yield* MetadataEngine;

        expect(yield* Effect.flip(engine.strip(new File(['plain text'], 'notes.txt', { type: 'text/plain' })))).toMatchObject({ subject: 'notes.txt', reason: { _tag: 'Unsupported' } });
    }).pipe(Effect.provide(metadata)),
);
