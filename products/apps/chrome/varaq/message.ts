import { Record, Schema, Struct } from 'effect';
import { Defaults } from '#/defaults';
import { release } from '#/overlay/release';
import { Rank } from '#/rank';

// --- [MODELS] --------------------------------------------------------------------------

const Mode = Schema.Literals(Record.keys(Defaults.ports));
const Phase = Schema.Literals(['Arming', 'Holding', 'Latched']);
const ActionKind = Schema.Literals(['close', 'mute', 'pin', 'duplicate', 'freeze', 'split', 'unsplit']);
const Target = Schema.TaggedUnion({ Tab: { tabId: Schema.Int, windowId: Schema.Int }, Closed: Struct.Record(['sessionId'], Schema.String) });
const SNAPSHOT = { tabs: Schema.Array(Rank.Tab), closed: Schema.Array(Rank.Closed) };
const CSS = Struct.Record(['css'], Schema.String);
const KEY = Struct.Record(['key'], Schema.String);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Message = {
    Mode,
    Phase,
    ActionKind,
    Target,
    HostIn: Schema.TaggedUnion({ Open: { ...KEY, ...Struct.Record(['src', 'title', 'style', 'css'], Schema.String), reveal: Schema.Boolean }, Reveal: KEY, Theme: CSS, Var: { name: Schema.Literals(['--page-zoom', '--panel-block']), value: Schema.String }, [release.message.close]: KEY }),
    HostOut: Schema.TaggedUnion({ Mounted: KEY, Blurred: KEY, Released: KEY, Dismissed: KEY }),
    ViewIn: Schema.TaggedUnion({
        Init: { hostTabId: Schema.Int, hostWindowId: Schema.Int, by: Schema.Int, phase: Phase, ...CSS, ...SNAPSHOT },
        Step: Struct.Record(['by'], Schema.Int),
        Reveal: {},
        Released: {},
        Theme: CSS,
        Updated: { ...SNAPSHOT, replaced: Schema.Array(Rank.Replacement) },
        Thumb: { url: Schema.String, blob: Schema.instanceOf(Blob) },
        Close: {},
    }),
    ViewOut: Schema.TaggedUnion({ Ready: KEY, Painted: {}, Resize: Struct.Record(['panelBlock'], Schema.Finite), Latched: {}, Unlatched: {}, Commit: { target: Target }, Cancel: {}, Action: { kind: ActionKind, tabId: Schema.Int } }),
    SubframeRelease: Schema.TaggedStruct(release.message.released, KEY),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
