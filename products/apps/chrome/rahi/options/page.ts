import { ExtensionPage } from '@rasm/web-extension/page';
import { ExtensionShortcut } from '@rasm/web-extension/shortcut';
import { DisplayShortcut } from '@rasm/web-ui/display/shortcut';
import { InputChoice } from '@rasm/web-ui/input/choice';
import { Localized } from '@rasm/web-ui/localized';
import { Part } from '@rasm/web-ui/part';
import { Effect, Layer, Option, Schema, Stream } from 'effect';
import { Command, Component, Subscription, UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlHead, HtmlSubscription } from 'effect/ui/html';
import type messages from '#/_locales/en/messages.json';
import { Navigation } from '#/navigation';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';

// --- [TYPES] ---------------------------------------------------------------------------

const Placement = Navigation.options.schema.fields.placement;
const Shortcuts = Schema.Array(Schema.instanceOf(ExtensionShortcut));
const Msg = UiSchema.TaggedEnum({ Shown: {}, Listed: { shortcuts: Shortcuts }, Opened: {}, Stored: { placement: Placement }, Picked: { placement: Placement }, Refused: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const getMessage = (key: keyof typeof messages, ...substitutions: readonly string[]): string => browser.i18n.getMessage(key, [...substitutions]);

const List = Command.make('Options.list', {}, () =>
    ExtensionShortcut.list.pipe(
        Effect.map((shortcuts) => Msg.Listed({ shortcuts })),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => Component.noop),
    ),
);

const OpenSettings = Command.make('Options.openSettings', {}, () => Effect.as(Effect.ignoreCause(ExtensionShortcut.openSettings, { log: 'Warn' }), Component.noop));

const Save = Command.make('Options.save', { args: { placement: Placement } }, (options) =>
    Navigation.options.set(options).pipe(
        Effect.as(Component.noop),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => Msg.Refused()),
    ),
);

const storedPlacement = Subscription.make(
    'storedPlacement',
    Navigation.options.values.pipe(
        Stream.map(({ placement }) => Msg.Stored({ placement })),
        Stream.catchCause((cause) => Stream.fromEffectDrain(Effect.logWarning(cause))),
    ),
);

const Options = Html.component({ name: 'Options', props: Navigation.options.schema, model: Schema.Struct({ shortcuts: Shortcuts, placement: Placement, isRefused: Schema.Boolean }), message: Msg, reads: Localized.reads }).make({
    init: ($) => $.set({ shortcuts: [], placement: $.props.placement, isRefused: false }).run(List.make({})),
    head: () => (browser.extension.inIncognitoContext ? [HtmlHead.htmlData('data-scheme', 'dark')] : []),
    subscriptions: () => [storedPlacement, HtmlSubscription.onVisibility((visible) => (visible ? Msg.Shown() : undefined)), HtmlSubscription.onWindow('focus', Msg.Shown())],
    update: {
        Shown: ($) => $.run(List.make({})),
        Listed: ($, { shortcuts }) => $.evolve({ shortcuts }),
        Opened: ($) => $.run(OpenSettings.make({})),
        Stored: ($, { placement }) => $.evolve({ placement }),
        Picked: ($, { placement }) => $.evolve({ isRefused: false }).run(Save.make({ placement })),
        Refused: ($) => $.evolve({ isRefused: true }),
    },
    view: (h, { shortcuts, placement, isRefused }) =>
        Part(h.main, 'page')
            .style({ '--page-inline-size': '36rem' })
            .children(
                Part(h.h1, 'heading').children(getMessage('name')),
                Part(h.section, 'stack', { align: 'start' })
                    .attr('aria-labelledby', h.id('shortcuts'))
                    .children(
                        Part(h.h2, 'title').attr('id', h.id('shortcuts')).children(getMessage('shortcuts')),
                        Part(h.p, 'description').children(getMessage('shortcuts_note')),
                        Part(h.dl, 'facts').children(
                            shortcuts
                                .filter(({ description }) => description !== '')
                                .flatMap(({ name, description, keys, suggestion, isMissing }) => [
                                    h.dt.key(`${name} description`).children(description),
                                    h.dd.key(name).children(isMissing ? Part(h.span, 'badge', { tone: 'warning' }).children(getMessage('unset'), ...Option.toArray(Option.map(suggestion, (suggested) => DisplayShortcut(h, { keys: suggested })))) : Part(h.kbd, 'shortcut').children(keys)),
                                ]),
                        ),
                        Part(h.button, 'button').attr('type', 'button').on('click', Msg.Opened()).children(getMessage('open_shortcuts')),
                    ),
                InputChoice(h, { label: getMessage('placement'), value: placement, options: Placement.to.literals.map((value) => ({ value, label: getMessage(`placement_${value}`) })), errors: isRefused ? [getMessage('unsaved')] : [], onCommit: (picked) => Msg.Picked({ placement: picked }) }),
            ),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Navigation.options.get.pipe(
    Effect.flatMap((options) => Layer.launch(BrowserHost.mount(Options, options, document.body))),
    ExtensionPage.run,
);
