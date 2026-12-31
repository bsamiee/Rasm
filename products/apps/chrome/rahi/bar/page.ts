import addGlyph from '@material-symbols/svg-400/rounded/add.svg';
import searchGlyph from '@material-symbols/svg-400/rounded/search.svg';
import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionFrame } from '@rasm/web-extension/frame';
import { runPage } from '@rasm/web-extension/run-page';
import { CommandPalette } from '@rasm/web-ui/commands/palette';
import { CommandRegistry } from '@rasm/web-ui/commands/registry';
import { Icon } from '@rasm/web-ui/display/icon';
import { Effect, Layer, Schema, Struct, UndefinedOr } from 'effect';
import { AsyncResult, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Head, UiSchema } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';
import type messages from '#/_locales/en/messages.json';
import { Destination } from '#/bar/destination';
import { Suggestion } from '#/bar/suggestion';
import { Navigation } from '#/navigation';
import 'virtual:@rasm/web-ui/theme.css';
import '#/bar/page.css';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = 'bar';
const CHORDS = { background: 'Mod+Enter', window: 'Shift+Enter' } as const;
const NOTHING_FOUND: typeof Suggestion.Found.Type = { bookmarks: [], visits: [] };

// --- [TYPES] ---------------------------------------------------------------------------

const Exit = { Chosen: { destination: Destination, disposition: Destination.Disposition }, Dismissed: {} };
const Model = Schema.Struct({ text: Schema.String, query: Schema.String, sources: Suggestion.Sources, found: Suggestion.Found, ...Struct.Record(['isFinding', 'isRevealed'], Schema.Boolean) });
const Msg = UiSchema.TaggedEnum({ ...Exit, Revealed: { typed: Schema.String }, Queried: { text: Schema.String }, Found: { found: Suggestion.Found }, Closed: { tabId: Schema.Int }, Listed: { sources: Suggestion.Sources } });
const BarEvent = UiSchema.TaggedEnum(Exit);

// --- [OPERATIONS] ----------------------------------------------------------------------

const getMessage = (key: keyof typeof messages, ...substitutions: readonly string[]): string => browser.i18n.getMessage(key, [...substitutions]);
const display = (url: string): string => url.replace(/^https?:\/\/(?:www\.)?/v, '').replace(/\/$/v, '');

// --- [COMMANDS]

const Find = Command.make('Bar.find', { args: { text: Schema.String }, mode: 'switch' }, ({ text }) => Effect.map(text === '' ? Effect.succeed(NOTHING_FOUND) : Suggestion.find(text), (found) => Msg.Found({ found })));

const List = Command.make('Bar.list', { args: { close: Schema.optionalKey(Schema.Int), originId: Schema.Int } }, ({ close, originId }) =>
    (close === undefined ? Effect.void : ExtensionError.call('tab close', () => browser.tabs.remove(close))).pipe(
        Effect.andThen(Suggestion.readSources(originId)),
        Effect.map((sources) => Msg.Listed({ sources })),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => Component.noop),
    ),
);

// --- [ROWS]

const toCommand = ({ destination, id, group, title, url }: typeof Suggestion.Type) => {
    const isTyped = group === undefined;
    return {
        id,
        label: Destination.match(destination, { Blank: () => getMessage('blank'), Search: ({ text }) => getMessage('search', text), Address: () => (isTyped ? display(url) : title), Tab: () => title }),
        ...(!isTyped && { description: display(url) }),
        ...(group !== undefined && { group: getMessage(group) }),
        defaultAction: 'foreground',
        actions: [
            ...Destination.Disposition.literals
                .filter((disposition) => disposition !== 'background' || destination._tag !== 'Tab')
                .map((disposition) => ({ id: disposition, label: getMessage(destination._tag === 'Tab' && disposition === 'foreground' ? 'switch' : `open_${disposition}`), ...(disposition !== 'foreground' && { shortcut: CHORDS[disposition] }), message: Msg.Chosen({ destination, disposition }) })),
            ...(destination._tag === 'Tab' ? [{ id: 'close', label: getMessage('close'), tone: 'danger' as const, shortcut: 'Mod+Backspace' as const, message: Msg.Closed({ tabId: destination.tabId }) }] : []),
        ],
    };
};

const drawLeading = (h: Html.H<typeof Msg.Type>, { destination, url }: typeof Suggestion.Type) => {
    const drawFavicon = () => (url === '' ? undefined : h.img.attrs({ class: 'favicon', src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: url, size: '32' }).toString()}`), alt: '', width: '16', height: '16' }));
    return Destination.match(destination, { Blank: () => Icon(h, Icon.Mask.make({ url: addGlyph })), Search: () => Icon(h, Icon.Mask.make({ url: searchGlyph })), Address: drawFavicon, Tab: drawFavicon });
};

// --- [COMPONENT]

const Bar = Html.component({ name: 'Bar', props: Schema.Struct({ originId: Schema.Int }), model: Model, message: Msg, events: BarEvent }).make({
    init: ($) => $.set({ text: '', query: '', sources: { tabs: [], sites: [] }, found: NOTHING_FOUND, isFinding: false, isRevealed: false }).run(List.make($.props)),
    head: () => [Head.title(getMessage('bar'))],
    subscriptions: () => [HtmlSubscription.shortcuts([{ key: 'Escape', whileTyping: true, message: Msg.Dismissed() }])],
    update: {
        Revealed: ($, { typed }) => $.evolve({ isRevealed: true, query: typed + $.model.text }),
        Queried: ($, { text }) => $.evolve({ text, found: NOTHING_FOUND, isFinding: text.trim() !== '' }).run(Find.make({ text: text.trim() })),
        Found: ($, { found }) => $.evolve({ found, isFinding: false }),
        Chosen: ($, event) => $.emit(event),
        Closed: ($, { tabId }) => $.run(List.make({ ...$.props, close: tabId })),
        Listed: ($, { sources }) => $.evolve({ sources }),
        Dismissed: ($, event) => $.emit(event),
    },
    view: (h, { text, query, sources, found, isFinding, isRevealed }) => {
        const rows = Suggestion.list({ text, sources, found });
        const rowsById = new Map(rows.map((row) => [row.id, row]));
        return CommandRegistry(h, {
            view: () =>
                h.main
                    .class('bar')
                    .children(
                        CommandRegistry.offer(h, [{ id: ROOT, label: getMessage('bar'), result: AsyncResult.initial(isFinding), onQuery: (typed: string) => Msg.Queried({ text: typed }), actions: rows.map(toCommand) }]),
                        CommandPalette(h, {
                            placement: 'inline',
                            open: isRevealed,
                            root: ROOT,
                            query,
                            placeholder: getMessage('placeholder'),
                            fieldLeading: Icon(h, Icon.Mask.make({ url: searchGlyph })),
                            descriptionPlacement: 'inline',
                            clearOnEscape: false,
                            leading: ({ actionId }) => UndefinedOr.map(rowsById.get(actionId), (row) => drawLeading(h, row)),
                        }),
                    ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.gen(function* () {
    const frame = yield* ExtensionFrame;
    const origin = yield* Effect.fromOption(Navigation.origin(frame.tab));
    const dismiss = frame.isEmbedded ? frame.close : Navigation.dismiss(origin.id, location.href);
    yield* ExtensionFrame.run(Bar, { originId: origin.id }, { onReveal: (typed) => Msg.Revealed({ typed }), onEmit: (event) => (event._tag === 'Dismissed' ? dismiss : Navigation.open(origin, event, { isEmbedded: frame.isEmbedded, dismiss })).pipe(Effect.ignoreCause({ log: 'Warn' })) });
}).pipe(Effect.provide(Layer.merge(AtomRegistry.layer, ExtensionFrame.layer)), runPage);
