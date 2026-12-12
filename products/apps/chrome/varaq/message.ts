import { Schema } from 'effect';
import { Rank } from '#/rank';

// --- [TYPES] ---------------------------------------------------------------------------

type Target = Schema.TaggedUnion<{ readonly Tab: Schema.TaggedStruct<'Tab', { readonly tabId: Schema.Int; readonly windowId: Schema.Int }>; readonly Closed: Schema.TaggedStruct<'Closed', Readonly<Record<'sessionId', Schema.String>>> }>;

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(['overlay', 'popup']);
const ActionKind = Schema.Literals(['close', 'mute', 'pin', 'duplicate', 'freeze', 'split', 'unsplit']);
const Target: Target = Schema.TaggedUnion({ Tab: { tabId: Schema.Int, windowId: Schema.Int }, Closed: { sessionId: Schema.String } });
const SNAPSHOT: { readonly tabs: Schema.$Array<typeof Rank.Tab>; readonly closed: Schema.$Array<typeof Rank.Closed> } = { tabs: Schema.Array(Rank.Tab), closed: Schema.Array(Rank.Closed) };
const KEYED: Readonly<Record<'key', Schema.String>> = { key: Schema.String };
const CSS: Readonly<Record<'css', Schema.String>> = { css: Schema.String };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Message = {
    Mode,
    ActionKind,
    Target,
    HostIn: Schema.TaggedUnion({
        Open: { ...KEYED, src: Schema.String, title: Schema.String, style: Schema.String, css: Schema.String, reveal: Schema.Boolean },
        Reveal: KEYED,
        Theme: CSS,
        Var: { name: Schema.Literals(['--page-zoom', '--panel-block']), value: Schema.String },
        Close: KEYED,
    }),
    HostOut: Schema.TaggedUnion({ Mounted: KEYED, Blurred: KEYED, Released: KEYED, Dismissed: KEYED }),
    ViewIn: Schema.TaggedUnion({
        Init: { hostTabId: Schema.Int, hostWindowId: Schema.Int, by: Schema.Int, held: Schema.Boolean, revealed: Schema.Boolean, ...CSS, ...SNAPSHOT },
        Step: { by: Schema.Int },
        Reveal: {},
        Released: {},
        Theme: CSS,
        Updated: SNAPSHOT,
        Thumb: { url: Schema.String, blob: Schema.instanceOf(Blob) },
        Close: {},
    }),
    ViewOut: Schema.TaggedUnion({
        Ready: { ...KEYED, mode: Mode },
        Resize: { panelBlock: Schema.Finite },
        Latched: {},
        Unlatched: {},
        Commit: { target: Target },
        Cancel: {},
        Action: { kind: ActionKind, tabId: Schema.Int },
    }),
    SubframeRelease: Schema.TaggedStruct('SubframeRelease', KEYED),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
