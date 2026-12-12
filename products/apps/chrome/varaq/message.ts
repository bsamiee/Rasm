import { Schema } from 'effect';
import { Rank } from '#/rank';

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(['overlay', 'popup']);

const ActionKind = Schema.Literals(['close', 'mute', 'pin', 'duplicate', 'freeze', 'split', 'unsplit']);

const Target = Schema.TaggedUnion({
    Tab: { tabId: Schema.Int, windowId: Schema.Int },
    Closed: { sessionId: Schema.String },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Message = {
    Mode,
    ActionKind,
    Target,
    HostIn: Schema.TaggedUnion({
        Open: { key: Schema.String, src: Schema.String, title: Schema.String, style: Schema.String, css: Schema.String, reveal: Schema.Boolean },
        Reveal: { key: Schema.String },
        Theme: { css: Schema.String },
        Var: { name: Schema.Literals(['--page-zoom', '--panel-block']), value: Schema.String },
        Close: { key: Schema.String },
    }),
    HostOut: Schema.TaggedUnion({
        Mounted: { key: Schema.String },
        Blurred: { key: Schema.String },
        Released: { key: Schema.String },
        Dismissed: { key: Schema.String },
    }),
    ViewIn: Schema.TaggedUnion({
        Init: {
            key: Schema.String,
            mode: Mode,
            hostTabId: Schema.Int,
            hostWindowId: Schema.Int,
            by: Schema.Int,
            held: Schema.Boolean,
            revealed: Schema.Boolean,
            materialCss: Schema.String,
            tabs: Schema.Array(Rank.Tab),
            closed: Schema.Array(Rank.Closed),
        },
        Step: { by: Schema.Int },
        Reveal: {},
        Released: {},
        Theme: { materialCss: Schema.String },
        Updated: { tabs: Schema.Array(Rank.Tab), closed: Schema.Array(Rank.Closed) },
        Thumb: { url: Schema.String, blob: Schema.instanceOf(Blob) },
        Close: {},
    }),
    ViewOut: Schema.TaggedUnion({
        Ready: { key: Schema.String, mode: Mode },
        Resize: { panelBlock: Schema.Finite },
        Latched: {},
        Unlatched: {},
        Commit: { target: Target },
        Cancel: {},
        Action: { kind: ActionKind, tabId: Schema.Int },
    }),
    SubframeRelease: Schema.TaggedStruct('SubframeRelease', { key: Schema.String }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
