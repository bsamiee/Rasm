import { Schema, Struct } from 'effect';
import { RecentTabs } from '#/recent-tabs';

// --- [TYPES] ---------------------------------------------------------------------------

const Resize = Struct.Record(['blockSize'], Schema.Finite);
const Delta = Struct.Record(['delta'], Schema.Int);

const Message = {
    ToContentScript: Schema.TaggedUnion({ Reveal: {}, Resize }),
    ToSwitcher: Schema.TaggedUnion({ Init: { css: Schema.String, recent: RecentTabs, held: Schema.Boolean, ...Delta }, Step: Delta, Released: {}, Previews: { sendPreviews: Schema.Record(Schema.String, Schema.NullOr(Schema.instanceOf(Blob))) } }),
    FromSwitcher: Schema.TaggedUnion({ Painted: {}, Resize, Closed: {}, Previews: { urls: Schema.Array(Schema.String) } }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
