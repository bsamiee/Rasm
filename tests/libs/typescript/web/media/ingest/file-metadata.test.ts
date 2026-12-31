import { assert, layer } from '@effect/vitest';
import { createCanvas } from '@napi-rs/canvas';
import { FileMetadata } from '@rasm/web-media/ingest/file-metadata';
import { WebMediaMetadata } from '@rasm/web-media/metadata';
import { type ExifTags, parseMetadata, writeMetadata } from '@uswriting/exiftool';
import { Effect, Layer, Option, Record, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeTags = Schema.decodeUnknownEffect(Schema.fromJsonString(Schema.Tuple([Schema.Record(Schema.String, Schema.Unknown)])));
const zoned = Schema.decodeSync(Schema.DateTimeZonedFromString);

const readTags = Effect.fnUntraced(function* (file: File, names: readonly string[]) {
    const { data } = yield* Effect.promise(() => parseMetadata(file, { args: ['-json', '-n', ...names.map((name) => `-${name}`)] }));
    const [tags] = yield* decodeTags(data);
    return Record.remove(tags, 'SourceFile');
});

// --- [FIXTURES] ------------------------------------------------------------------------

const photograph = () => {
    const canvas = createCanvas(8, 6);
    const context = canvas.getContext('2d');
    context.fillStyle = '#9180ab';
    context.fillRect(0, 0, 8, 6);
    return new File([new Uint8Array(canvas.encodeSync('jpeg'))], 'survey.jpg', { type: 'image/jpeg', lastModified: 1_745_000_000_000 });
};

const writeSample = Effect.fnUntraced(function* (tags: ExifTags) {
    const file = photograph();
    const written = yield* Effect.promise(() => writeMetadata(file, tags));
    return new File([yield* Effect.fromNullishOr(written.data)], file.name, { type: file.type, lastModified: file.lastModified });
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(FileMetadata.layer, { excludeTestServices: true })('file metadata', (it) => {
    it.effect.each([
        {
            holds: 'a capture date in its own zone before the date it was digitized, and a whole camera',
            tags: { DateTimeOriginal: '2024:04:13 15:42:07', OffsetTimeOriginal: '+03:30', CreateDate: '2021:01:02 01:02:03', OffsetTimeDigitized: '+00:00', Make: 'Nikon', Model: 'Z 8', LensModel: 'NIKKOR Z 24-70mm f/2.8 S', Creator: ['Architect', 'Surveyor'], Copyright: 'Studio' },
            described: { capturedAt: zoned('2024-04-13T15:42:07+03:30'), camera: { make: 'Nikon', model: 'Z 8', lens: 'NIKKOR Z 24-70mm f/2.8 S' }, creator: 'Architect, Surveyor', copyright: 'Studio' },
        },
        { holds: 'the date it was digitized alone, and a maker without a model', tags: { CreateDate: '2024:01:02 03:04:05', OffsetTimeDigitized: '+00:00', Make: 'Canon', Creator: 'First' }, described: { capturedAt: zoned('2024-01-02T03:04:05+00:00'), creator: 'First' } },
        { holds: 'its color profile alone', tags: {}, described: {} },
    ])(
        'describes a photograph that holds $holds',
        Effect.fnUntraced(function* ({ tags, described }) {
            const { read } = yield* FileMetadata;

            assert.deepStrictEqual(yield* read(yield* writeSample(tags)), WebMediaMetadata.make({ ...described, colorProfile: 'sRGB' }));
        }),
    );

    it.effect(
        'answers for each file what an interpreter answers that saw no other, also when all are asked for at once',
        Effect.fnUntraced(function* () {
            const full = yield* writeSample({ Title: 'Courtyard', Creator: 'First', City: 'Isfahan', GPSLatitude: 30, GPSLatitudeRef: 'N', SerialNumber: '40127', Rating: 4 });
            const files = [full, new File([full.slice(0, 300)], 'cut.jpg'), yield* writeSample({ Creator: 'Second' }), photograph(), full];
            const answer = Effect.fnUntraced(function* (file: File) {
                const { read, strip, write } = yield* FileMetadata;
                const bytes = Effect.flatMap((written: File) => Effect.promise(() => written.bytes()));
                return yield* Effect.all({ read: read(file), stripped: bytes(strip(file)), written: bytes(write(file, { Description: file.name })) }, { concurrency: 'unbounded', mode: 'result' });
            });
            const kept = yield* Effect.forEach(files, answer, { concurrency: 'unbounded' });
            const fresh = yield* Effect.forEach(files, (file) => Effect.provide(answer(file), Layer.fresh(FileMetadata.layer)));

            assert.deepStrictEqual(kept, fresh);
            assert.deepStrictEqual(
                kept.map(({ read }) => Option.map(Result.getSuccess(read), ({ creator }) => creator)),
                ['First', undefined, 'Second', undefined, 'First'].map(Option.some),
            );
        }),
    );

    it.effect(
        'strips the place and the serial number of a photograph and keeps its other tags, name, type and date',
        Effect.fnUntraced(function* () {
            const { strip } = yield* FileMetadata;
            const names = ['GPSLatitude', 'GPSLongitude', 'SerialNumber', 'Copyright', 'Model'];
            const file = yield* writeSample({ Model: 'ILCE-7M4', SerialNumber: '40127', Copyright: 'Studio', GPSLatitude: 30, GPSLatitudeRef: 'N', GPSLongitude: 97, GPSLongitudeRef: 'W' });
            const stripped = yield* strip(file);

            assert.deepStrictEqual(yield* Effect.forEach([file, stripped], (each) => readTags(each, names)), [
                { GPSLatitude: 30, GPSLongitude: -97, SerialNumber: 40_127, Copyright: 'Studio', Model: 'ILCE-7M4' },
                { Copyright: 'Studio', Model: 'ILCE-7M4' },
            ]);
            assert.deepStrictEqual([stripped.name, stripped.type, stripped.lastModified], [file.name, file.type, file.lastModified]);
        }),
    );

    it.effect(
        'writes numbers, lists and Persian text as another ExifTool reads them, and removes a tag given no text',
        Effect.fnUntraced(function* () {
            const { read, write } = yield* FileMetadata;
            const written = yield* write(yield* writeSample({ Copyright: 'Studio' }), { Title: 'حیاط مرکزی', Creator: ['نقشه‌بردار', 'Architect'], GPSLatitude: 35.6892, GPSLatitudeRef: 'N', Copyright: '' });

            assert.deepStrictEqual(yield* readTags(written, ['Title', 'Creator', 'GPSLatitude', 'Copyright']), { Title: 'حیاط مرکزی', Creator: ['نقشه‌بردار', 'Architect'], GPSLatitude: 35.6892 });
            assert.deepStrictEqual(yield* read(written), WebMediaMetadata.make({ title: 'حیاط مرکزی', creator: 'نقشه‌بردار, Architect', colorProfile: 'sRGB' }));
        }),
    );

    it.effect(
        'refuses text, a photograph cut short, a tag ExifTool does not know and a file moved while it is read, each with its reason, and reads on',
        Effect.fnUntraced(function* () {
            const { read, strip, write } = yield* FileMetadata;
            const whole = yield* writeSample({ Creator: 'Studio' });
            const moved = Object.assign(new File([whole], 'moved.jpg'), { slice: () => Object.assign(new Blob(), { arrayBuffer: () => Promise.reject(new DOMException('File moved', 'NotFoundError')) }) });
            const refusals = yield* Effect.all([Effect.flip(strip(new File(['plain text'], 'notes.txt', { type: 'text/plain' }))), Effect.flip(strip(new File([whole.slice(0, 300)], 'cut.jpg'))), Effect.flip(write(whole, { NoSuchTag: 'text' })), Effect.flip(read(moved))]);

            assert.deepStrictEqual(
                refusals.map(({ reason, subject }) => [subject, reason._tag]),
                [
                    ['notes.txt', 'Unsupported'],
                    ['cut.jpg', 'Unreadable'],
                    ['survey.jpg', 'Unreadable'],
                    ['moved.jpg', 'Unreadable'],
                ],
            );
            assert.deepStrictEqual(yield* read(whole), WebMediaMetadata.make({ creator: 'Studio', colorProfile: 'sRGB' }));
        }),
    );
});
