import addGlyph from '@material-symbols/svg-400/rounded/add.svg';
import searchGlyph from '@material-symbols/svg-400/rounded/search.svg';
import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionFrame } from '@rasm/web-extension/frame';
import { CommandPalette } from '@rasm/web-ui/commands/palette';
import { CommandRegistry } from '@rasm/web-ui/commands/registry';
import { Icon } from '@rasm/web-ui/display/icon';
import { Effect, Layer, Option, Schema, Struct, UndefinedOr } from 'effect';
import { AsyncResult, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Head, UiSchema } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';
import type messages from '#/_locales/en/messages.json';
import { Destination } from '#/bar/destination';
import { Suggestion } from '#/bar/suggestion';
import 'virtual:@rasm/web-ui/theme.css';
import '#/bar/page.css';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = 'bar';
const CHORDS = { foreground: 'Alt+Enter', background: 'Mod+Enter', window: 'Shift+Enter', current: 'Alt+Enter' } as const satisfies Record<typeof Destination.Disposition.Type, string>;
const OFFERED = { Blank: ['foreground', 'window', 'current'], Address: Destination.Disposition.literals, Search: Destination.Disposition.literals, Tab: ['foreground', 'window'] } as const satisfies Record<(typeof Destination.Type)['_tag'], readonly (typeof Destination.Disposition.Type)[]>;
const NOTHING_FOUND: typeof Suggestion.Found.Type = { bookmarks: [], visits: [] };

// --- [TYPES] ---------------------------------------------------------------------------

const Opening = Schema.Struct({ disposition: Destination.Disposition, origin: Destination.Origin, sources: Suggestion.Sources, text: Schema.String });
const Model = Schema.Struct({ text: Schema.String, query: Schema.String, sources: Suggestion.Sources, found: Suggestion.Found, ...Struct.Record(['isFinding', 'isRevealed'], Schema.Boolean) });
const Msg = UiSchema.TaggedEnum({ Revealed: { typed: Schema.String }, Queried: { text: Schema.String }, Found: { found: Suggestion.Found }, Chosen: { destination: Destination, disposition: Destination.Disposition }, Closed: { tabId: Schema.Int }, Listed: { sources: Suggestion.Sources }, Dismissed: {} });
const BarEvent = UiSchema.TaggedEnum({ Closed: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const getMessage = (key: keyof typeof messages, ...substitutions: readonly string[]): string => browser.i18n.getMessage(key, [...substitutions]);
const display = (url: string): string => url.replace(/^https?:\/\/(?:www\.)?/v, '').replace(/\/$/v, '');

// --- [COMMANDS]

const Find = Command.make('Bar.find', { args: { text: Schema.String }, mode: 'switch' }, ({ text }) => Effect.map(Suggestion.find(text), (found) => Msg.Found({ found })));

const CloseTab = Command.make('Bar.closeTab', { args: { tabId: Schema.Int, originId: Schema.Int } }, ({ tabId, originId }) =>
    ExtensionError.call('tab close', () => browser.tabs.remove(tabId)).pipe(
        Effect.andThen(Suggestion.readSources(originId)),
        Effect.map((sources) => Msg.Listed({ sources })),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => Component.noop),
    ),
);

const Open = Command.make('Bar.open', { args: { destination: Destination, disposition: Destination.Disposition, origin: Destination.Origin } }, ({ destination, disposition, origin }) => Destination.open(destination, disposition, origin).pipe(Effect.ignoreCause({ log: 'Warn' }), Effect.as(Msg.Dismissed())));

// --- [ROWS]

const toCommand = ({ destination, id, group, title, url }: typeof Suggestion.Type, preferred: typeof Destination.Disposition.Type) => {
    const offered: readonly (typeof Destination.Disposition.Type)[] = OFFERED[destination._tag];
    const primary = offered.includes(preferred) ? preferred : 'foreground';
    const isTyped = id === destination._tag;
    return {
        id,
        label: Destination.match(destination, { Blank: () => getMessage('blank'), Search: ({ text }) => getMessage('search', text), Address: () => (isTyped ? display(url) : title), Tab: () => title }),
        ...(!isTyped && { description: display(url) }),
        ...(group !== undefined && { group: getMessage(group) }),
        defaultAction: primary,
        actions: [
            ...[primary, ...offered.filter((disposition) => disposition !== primary)].map((disposition) => ({
                id: disposition,
                label: getMessage(destination._tag === 'Tab' && disposition === 'foreground' ? 'switch' : `open_${disposition}`),
                ...(disposition !== primary && { shortcut: CHORDS[disposition] }),
                message: Msg.Chosen({ destination, disposition }),
            })),
            ...(destination._tag === 'Tab' ? [{ id: 'close', label: getMessage('close'), tone: 'danger' as const, shortcut: 'Mod+Backspace' as const, message: Msg.Closed({ tabId: destination.tabId }) }] : []),
        ],
    };
};

const drawLeading = (h: Html.H<typeof Msg.Type>, { destination, url }: typeof Suggestion.Type) => {
    const drawFavicon = () => (url === '' ? undefined : h.img.attrs({ class: 'favicon', src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: url, size: '32' }).toString()}`), alt: '', width: '16', height: '16' }));
    return Destination.match(destination, { Blank: () => Icon(h, Icon.Mask.make({ url: addGlyph })), Search: () => Icon(h, Icon.Mask.make({ url: searchGlyph })), Address: drawFavicon, Tab: drawFavicon });
};

// --- [COMPONENT]

const Bar = Html.component({ name: 'Bar', props: Opening, model: Model, message: Msg, events: BarEvent }).make({
    init: ($) => {
        const { text, sources } = $.props;
        const isFinding = text.trim() !== '';
        return $.set({ text, query: text, sources, found: NOTHING_FOUND, isFinding, isRevealed: false }).run(...(isFinding ? [Find.make({ text })] : []));
    },
    head: () => [Head.title(getMessage('bar'))],
    subscriptions: () => [HtmlSubscription.shortcuts([{ key: 'Escape', whileTyping: true, message: Msg.Dismissed() }])],
    update: {
        Revealed: ($, { typed }) => $.evolve({ isRevealed: true, ...(typed !== '' && { query: $.model.text === $.props.text ? typed : `${typed}${$.model.text}` }) }),
        Queried: ($, { text }) => {
            const isFinding = text.trim() !== '';
            return $.evolve({ text, isFinding, ...(!isFinding && { found: NOTHING_FOUND }) }).run(...(isFinding ? [Find.make({ text })] : []));
        },
        Found: ($, { found }) => $.evolve({ found, isFinding: false }),
        Chosen: ($, { destination, disposition }) => $.run(Open.make({ destination, disposition, origin: $.props.origin })),
        Closed: ($, { tabId }) => $.run(CloseTab.make({ tabId, originId: $.props.origin.id })),
        Listed: ($, { sources }) => $.evolve({ sources }),
        Dismissed: ($) => $.emit(BarEvent.Closed()),
    },
    view: (h, { text, query, sources, found, isFinding, isRevealed }) => {
        const rows = Suggestion.list({ text, sources, found });
        const rowsById = new Map<string, typeof Suggestion.Type>(rows.map((row) => [`${ROOT}/${row.id}`, row]));
        return CommandRegistry(h, {
            view: () =>
                h.main
                    .class('bar')
                    .children(
                        CommandRegistry.offer(h, [{ id: ROOT, label: getMessage('bar'), result: AsyncResult.initial(isFinding), onQuery: (typed: string) => Msg.Queried({ text: typed }), actions: rows.map((row) => toCommand(row, h.props.disposition)) }]),
                        CommandPalette(h, { placement: 'inline', open: isRevealed, root: ROOT, query, placeholder: getMessage('placeholder'), leading: ({ id }) => UndefinedOr.map(rowsById.get(id), (row) => drawLeading(h, row)) }),
                    ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const barPage = Effect.gen(function* () {
    const { tab, close } = yield* ExtensionFrame;
    const { id = browser.tabs.TAB_ID_NONE, windowId, incognito, url, pendingUrl } = yield* Effect.fromOption(tab);
    const disposition = Option.getOrElse(Schema.decodeUnknownOption(Destination.Disposition)(new URLSearchParams(location.search).get('disposition')), () => 'foreground' as const);
    const sources = yield* Suggestion.readSources(id);
    const address = [url, pendingUrl].find(Boolean) ?? '';
    yield* ExtensionFrame.run(Bar, { disposition, origin: { id, windowId, incognito }, sources, text: disposition === 'current' ? address : '' }, { onReveal: (typed) => Msg.Revealed({ typed }), onEmit: () => close });
}).pipe(Effect.provide(Layer.merge(AtomRegistry.layer, ExtensionFrame.layer)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { barPage };
