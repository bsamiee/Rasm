import type { SwitcherSession } from '@rasm/web-interaction/keyboard/switcher-session';
import { Record, Schema, Struct } from 'effect';
import { Defaults } from '#/defaults';
import { release } from '#/overlay/release';
import { Rank } from '#/rank';

// --- [TYPES] ---------------------------------------------------------------------------

const Mode = Schema.Literals(Record.keys(Defaults.ports));
const State = Schema.Literals(['Arming', 'Holding', 'Latched'] as const satisfies readonly (typeof SwitcherSession.State.Type)['_tag'][]);
const ActionKind = Schema.Literals(['close', 'mute', 'pin', 'duplicate', 'freeze', 'split', 'unsplit']);
const Target = Schema.TaggedUnion({ Tab: { tabId: Schema.Int, windowId: Schema.Int }, Closed: Struct.Record(['sessionId'], Schema.String) });
const SNAPSHOT = { tabs: Schema.Array(Rank.Tab), closed: Schema.Array(Rank.Closed) };
const CSS = Struct.Record(['css'], Schema.String);
const KEY = Struct.Record(['key'], Schema.String);
const PANEL = Struct.Record(['panelBlock'], Schema.Finite);

const Message = {
    Mode,
    State,
    ActionKind,
    Target,
    HostIn: Schema.TaggedUnion({ Open: { ...KEY, ...CSS, ...PANEL, ...Struct.Record(['src', 'title'], Schema.String), zoom: Schema.Finite, reveal: Schema.Boolean }, Reveal: KEY, Theme: CSS, Resize: PANEL, [release.message.close]: KEY }),
    HostOut: Schema.TaggedUnion({ Mounted: KEY, Blurred: KEY, Released: KEY, Dismissed: KEY }),
    ViewIn: Schema.TaggedUnion({
        Init: { hostTabId: Schema.Int, hostWindowId: Schema.Int, by: Schema.Int, state: State, ...CSS, ...SNAPSHOT },
        Step: Struct.Record(['by'], Schema.Int),
        Reveal: {},
        Released: {},
        Theme: CSS,
        Updated: { ...SNAPSHOT, replaced: Schema.Array(Rank.Replacement) },
        Thumb: { url: Schema.String, blob: Schema.instanceOf(Blob) },
        Close: {},
    }),
    ViewOut: Schema.TaggedUnion({ Ready: KEY, Painted: {}, Resize: PANEL, Latched: {}, Unlatched: {}, Commit: { target: Target }, Cancel: {}, Copy: Struct.Record(['url'], Schema.String), Action: { kind: ActionKind, tabId: Schema.Int } }),
    SubframeRelease: Schema.TaggedStruct(release.message.released, KEY),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
