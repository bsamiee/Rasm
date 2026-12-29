import { Array, Schema } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { Transferable } from 'effect/workers';
import { MediaAsset } from '#/asset';
import { WebMediaError } from '#/errors';
import { MediaConversion } from '#/ingest/media-conversion';
import { Ladder } from '#/ladder';
import { WebMediaMetadata } from '#/metadata';
import { Rendition } from '#/rendition';

// --- [TYPES] ---------------------------------------------------------------------------

const count = Schema.Int.check(Schema.isGreaterThan(0));
const { file } = MediaConversion.Event.cases.Written.fields;
const blob = Schema.instanceOf(Blob).pipe(Transferable.schema(Array.empty));

const IngestRpcs = RpcGroup.make(
    Rpc.make('ingest', {
        payload: {
            file,
            ladder: Ladder,
            concurrency: Schema.optional(Schema.Union([count, Schema.Literal('unbounded')])),
            peakCount: Schema.optional(count),
            poster: Schema.optional(Schema.Union([blob, Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))])),
            metadata: Schema.optional(Schema.Literals([...MediaConversion.fields.metadata.schema.literals, 'skip'])),
        },
        success: Schema.Struct({ asset: MediaAsset, file, encoded: Schema.Array(Schema.Struct({ rendition: Rendition, blob })) }),
        error: WebMediaError,
    }),
    Rpc.make('convert', { payload: { file, conversion: MediaConversion }, success: MediaConversion.Event, error: WebMediaError, stream: true }),
    Rpc.make('readMetadata', { payload: { file }, success: WebMediaMetadata, error: WebMediaError }),
    Rpc.make('stripMetadata', { payload: { file }, success: file, error: WebMediaError }),
    Rpc.make('writeMetadata', { payload: { file, tags: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean])) }, success: file, error: WebMediaError }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IngestRpcs };
