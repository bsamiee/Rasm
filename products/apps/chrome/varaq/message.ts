import { Schema, Struct } from 'effect';
import { RecentTabs } from '#/recent-tabs';

// --- [TYPES] ---------------------------------------------------------------------------

const Resize = Struct.Record(['blockSize'], Schema.Finite);
const Delta = Struct.Record(['delta'], Schema.Int);

const Message = {
    ToContentScript: Schema.TaggedUnion({ Reveal: {}, Resize }),
    ToSwitcher: Schema.TaggedUnion({ Init: { css: Schema.String, recent: RecentTabs, isHeld: Schema.Boolean, ...Delta }, Step: Delta, Released: {}, Previews: { previews: Schema.Record(Schema.String, Schema.NullOr(Schema.instanceOf(Blob))) } }),
    FromSwitcher: Schema.TaggedUnion({ Painted: {}, Resize, Closed: {}, Previews: { urls: Schema.Array(Schema.String) } }),
    ToFrames: Schema.Struct({ closed: Schema.String }),
    FromFrames: Schema.Struct({ released: Schema.String }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
