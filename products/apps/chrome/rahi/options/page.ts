import { ExtensionPage } from '@rasm/web-extension/page';
import { ExtensionShortcut } from '@rasm/web-extension/shortcut';
import { ReservedKeys } from '@rasm/web-interaction/keyboard/reserved';
import { CommandPalette } from '@rasm/web-ui/commands/palette';
import { DisplayShortcut } from '@rasm/web-ui/display/shortcut';
import { InputChoice } from '@rasm/web-ui/input/choice';
import { InputShortcut } from '@rasm/web-ui/input/shortcut';
import { Localized } from '@rasm/web-ui/localized';
import { Part } from '@rasm/web-ui/part';
import { Array, Effect, Layer, Option, Schema, Stream, Struct } from 'effect';
import { Command, Component, Subscription, UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlHead, HtmlSubscription } from 'effect/ui/html';
import type messages from '#/_locales/en/messages.json';
import { Navigation } from '#/navigation';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';

// --- [TYPES] ---------------------------------------------------------------------------

const Settings = Navigation.options.schema;
const Change = Settings.mapFields(Struct.map(Schema.optionalKey));
const Names = Schema.Array(Schema.Literals(Struct.keys(Settings.fields)));
const Shortcuts = Schema.Array(Schema.instanceOf(ExtensionShortcut));
const Msg = UiSchema.TaggedEnum({ Shown: {}, Listed: { shortcuts: Shortcuts }, Opened: {}, Stored: { settings: Settings }, Picked: { change: Change }, ...Struct.Record(['Saved', 'Refused'], { names: Names }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const getMessage = (key: keyof typeof messages): string => browser.i18n.getMessage(key);

const List = Command.make('Options.list', {}, () =>
    ExtensionShortcut.list.pipe(
        Effect.map((shortcuts) => Msg.Listed({ shortcuts })),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => Component.noop),
    ),
);

const OpenSettings = Command.make('Options.openSettings', {}, () => Effect.as(Effect.ignoreCause(ExtensionShortcut.openSettings, { log: 'Warn' }), Component.noop));

const Save = Command.make('Options.save', { args: Change, mode: 'queue' }, (change) => {
    const names = Struct.keys(change);
    return Navigation.options.set(change).pipe(
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.match({ onSuccess: () => Msg.Saved({ names }), onFailure: () => Msg.Refused({ names }) }),
    );
});

const storedSettings = Subscription.make(
    'storedSettings',
    Navigation.options.values.pipe(
        Stream.map((settings) => Msg.Stored({ settings })),
        Stream.catchCause((cause) => Stream.fromEffectDrain(Effect.logWarning(cause))),
    ),
);

const Options = Html.component({ name: 'Options', props: Settings, model: Schema.Struct({ shortcuts: Shortcuts, settings: Settings, refused: Names }), message: Msg, reads: Localized.reads }).make({
    init: ($) => $.set({ shortcuts: [], settings: $.props, refused: [] }).run(List.make({})),
    head: () => (browser.extension.inIncognitoContext ? [HtmlHead.htmlData('data-scheme', 'dark')] : []),
    subscriptions: () => [storedSettings, HtmlSubscription.onVisibility((visible) => (visible ? Msg.Shown() : undefined)), HtmlSubscription.onWindow('focus', Msg.Shown())],
    update: {
        Shown: ($) => $.run(List.make({})),
        Listed: ($, { shortcuts }) => $.evolve({ shortcuts }),
        Opened: ($) => $.run(OpenSettings.make({})),
        Stored: ($, { settings }) => $.evolve({ settings }),
        Picked: ($, { change }) => $.run(Save.make(change)),
        Saved: ($, { names }) => $.evolve({ refused: Array.difference(names) }),
        Refused: ($, { names }) => $.evolve({ refused: Array.union(names) }),
    },
    view: (h, { shortcuts, settings, refused }) =>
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
                        InputShortcut(h, { label: getMessage('close_shortcut'), value: settings.closeTab, reserved: [...ReservedKeys.hotkeysOf(), ...CommandPalette.reserved], errors: refused.includes('closeTab') ? [getMessage('unsaved')] : [], onCommit: (closeTab) => Msg.Picked({ change: { closeTab } }) }),
                    ),
                InputChoice(h, {
                    label: getMessage('placement'),
                    value: settings.placement,
                    options: Settings.fields.placement.to.literals.map((value) => ({ value, label: getMessage(`placement_${value}`) })),
                    errors: refused.includes('placement') ? [getMessage('unsaved')] : [],
                    onCommit: (placement) => Msg.Picked({ change: { placement } }),
                }),
            ),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Navigation.options.get.pipe(
    Effect.flatMap((options) => Layer.launch(BrowserHost.mount(Options, options, document.body))),
    ExtensionPage.run,
);
