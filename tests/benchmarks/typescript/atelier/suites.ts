import { BenchmarkError } from '@rasm/benchmark/errors';
import { AtelierSession } from '@rasm/testing-adobe/atelier-session';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Duration, Effect, Schema } from 'effect';
import { McpSchema } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

const ViewReply = Schema.Struct({ object: Schema.Struct({ width: Schema.Int, height: Schema.Int }) });

// --- [BENCHMARKS] ----------------------------------------------------------------------

const suites = {
    photoshop: Effect.fnUntraced(function* () {
        const { run, view } = yield* AtelierSession.make(UxpManifest.hosts.PS.product);

        const id = yield* Effect.acquireRelease(
            run(
                `const { app, action, imaging, constants } = require("photoshop");
const doc = await app.createDocument({ width: 2048, height: 1024, resolution: 72, mode: constants.NewDocumentMode.RGB, fill: constants.DocumentFill.TRANSPARENT, profile: "sRGB IEC61966-2.1" });
const pixels = Uint8Array.from({ length: doc.width * doc.height * 4 }, (_, index) => (index % 4 === 3 ? 255 : (index * 17) % 256));
const image = await imaging.createImageDataFromBuffer(pixels, { width: doc.width, height: doc.height, components: 4, chunky: true, colorSpace: "RGB", colorProfile: "sRGB IEC61966-2.1" });
await imaging.putPixels({ documentID: doc.id, layerID: doc.layers[0].id, imageData: image });
await image.dispose();
await action.batchPlay(Array.from({ length: 99 }, () => ({ _obj: "make", _target: [{ _ref: "layer" }] })), {});
return doc.id;`,
                Schema.Int,
            ),
            (opened) => run(`const { app } = require("photoshop");\nawait app.documents.find((item) => item.id === ${opened}).closeWithoutSaving();\nreturn true;`, Schema.Literal(true)).pipe(Effect.orDie),
        );

        const name = 'view 2048 x 1024 px document';

        const viewDocument = Effect.timed(view(`/document[@id=${id}]`)).pipe(
            Effect.flatMap(([wall, { content, structuredContent }]) => Effect.map(Schema.decodeUnknownEffect(ViewReply)(structuredContent), ({ object: { width, height } }) => ({ wall, images: content.filter(Schema.is(McpSchema.ImageContent)).length, ratio: width / height }))),
            Effect.filterOrFail(
                ({ images, ratio }) => images === 1 && ratio === 2,
                ({ images, ratio }) => BenchmarkError.of({ _tag: 'Mismatch', expected: '1 image twice as wide as high', actual: `${images} images of ratio ${ratio}` }, name),
            ),
            Effect.map(({ wall }) => Duration.toMillis(wall) * 1e6),
        );

        yield* viewDocument;
        return [{ name, metrics: { wall_ns: { samples: yield* Effect.all(Array.makeBy(6, () => viewDocument)) } } }];
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
