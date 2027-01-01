import addGlyph from '@material-symbols/svg-400/rounded/add.svg';
import searchGlyph from '@material-symbols/svg-400/rounded/search.svg';
import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionPage } from '@rasm/web-extension/page';
import { CommandPalette } from '@rasm/web-ui/commands/palette';
import { CommandRegistry } from '@rasm/web-ui/commands/registry';
import { Icon } from '@rasm/web-ui/display/icon';
import type { Hotkey } from '@tanstack/hotkeys';
import { Effect, Schema, Stream, Struct, UndefinedOr } from 'effect';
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

const NOTHING_FOUND: typeof Suggestion.Found.Type = { bookmarks: [], visits: [] };
const ROOT = 'bar';

// --- [TYPES] ---------------------------------------------------------------------------

const Exit = { Chosen: { destination: Destination, disposition: Destination.Disposition }, Dismissed: {} };
const BarEvent = UiSchema.TaggedEnum(Exit);
const Model = Schema.Struct({ text: Schema.String, query: Schema.String, sources: Suggestion.Sources, found: Suggestion.Found, ...Struct.Record(['isFinding', 'isRevealed'], Schema.Boolean) });
const Msg = UiSchema.TaggedEnum({ ...Exit, Revealed: { typed: Schema.String }, Queried: { text: Schema.String }, Found: { found: Suggestion.Found }, Close: Struct.pick(Destination.cases.Tab.fields, ['tabId']), Listed: { sources: Suggestion.Sources } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const getMessage = (key: keyof typeof messages, ...substitutions: readonly string[]): string => browser.i18n.getMessage(key, [...substitutions]);

// --- [COMMANDS]

const Find = Command.make('Bar.find', { args: { text: Schema.String }, mode: 'switch' }, ({ text }) => Effect.map(text === '' ? Effect.succeed(NOTHING_FOUND) : Suggestion.find(text), (found) => Msg.Found({ found })));

const Close = Command.make('Bar.close', { args: Msg.cases.Close }, ({ tabId }) => ExtensionError.call('tab close', () => browser.tabs.remove(tabId)).pipe(Effect.ignore({ log: 'Warn' }), Effect.as(Component.noop)));

// --- [ROWS]

const display = (url: string): string => url.replace(/^https?:\/\/(?:www\.)?/v, '').replace(/\/$/v, '');

const drawLeading = (h: Html.H<typeof Msg.Type>, { destination, url }: typeof Suggestion.Type) => {
    const drawFavicon = () => (url === '' ? undefined : h.img.attrs({ class: 'favicon', src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: url, size: '32' }).toString()}`), alt: '', width: '16', height: '16' }));
    return Destination.match(destination, { Blank: () => Icon(h, Icon.Mask.make({ url: addGlyph })), Search: () => Icon(h, Icon.Mask.make({ url: searchGlyph })), Address: drawFavicon, Tab: drawFavicon });
};

const toCommand = ({ destination, id, group, title, url }: typeof Suggestion.Type, closeTab: Hotkey) => {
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
                .map((disposition) => ({ id: disposition, label: getMessage(destination._tag === 'Tab' ? 'switch' : `open_${disposition}`), ...(disposition === 'background' && { shortcut: 'Mod+Enter' as const }), message: Msg.Chosen({ destination, disposition }) })),
            ...(destination._tag === 'Tab' ? [{ id: 'close', label: getMessage('close'), tone: 'danger' as const, quick: true, shortcut: closeTab, message: Msg.Close({ tabId: destination.tabId }) }] : []),
        ],
    };
};

// --- [COMPONENT]

const Bar = Html.component({ name: 'Bar', props: Navigation.options.schema.mapFields(Struct.pick(['closeTab'])), model: Model, message: Msg, events: BarEvent }).make({
    init: () => ({ text: '', query: '', sources: { tabs: [], sites: [] }, found: NOTHING_FOUND, isFinding: false, isRevealed: false }),
    head: () => [Head.title(getMessage('bar'))],
    subscriptions: () => [HtmlSubscription.shortcuts([{ key: 'Escape', whileTyping: true, message: Msg.Dismissed() }])],
    update: {
        Revealed: ($, { typed }) => $.evolve({ isRevealed: true, query: typed + $.model.text }),
        Queried: ($, { text }) => $.evolve({ text, found: NOTHING_FOUND, isFinding: text.trim() !== '' }).run(Find.make({ text: text.trim() })),
        Found: ($, { found }) => $.evolve({ found, isFinding: false }),
        Chosen: ($, event) => $.emit(event),
        Close: ($, event) => $.run(Close.make(event)),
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
                        CommandRegistry.offer(h, [{ id: ROOT, label: getMessage('bar'), result: AsyncResult.initial(isFinding), onQuery: (typed: string) => Msg.Queried({ text: typed }), actions: rows.map((row) => toCommand(row, h.props.closeTab)) }]),
                        CommandPalette(h, {
                            placement: 'inline',
                            limit: Math.max(rows.length, Destination.Disposition.literals.length),
                            fieldType: 'url',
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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.gen(function* () {
    const [page, { closeTab }] = yield* Effect.all([ExtensionPage.current, Navigation.options.get], { concurrency: 'unbounded' });
    const originId = yield* Effect.fromNullishOr((yield* Effect.fromOption(page.tab)).id);
    yield* page.mount(
        Bar,
        { closeTab },
        { messages: Stream.map(Suggestion.sources, (sources) => Msg.Listed({ sources })), onReveal: (typed) => Msg.Revealed({ typed }), onEmit: (event) => (event._tag === 'Dismissed' ? page.close : Navigation.open(originId, event).pipe(Effect.andThen(page.close), Effect.ignore({ log: 'Warn' }))) },
    );
}).pipe(Effect.provide(AtomRegistry.layer), ExtensionPage.run);
