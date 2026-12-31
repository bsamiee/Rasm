import { runPage } from '@rasm/web-extension/run-page';
import { InputField } from '@rasm/web-ui/input/field';
import { Part } from '@rasm/web-ui/part';
import { Effect, Schema, Stream, Struct } from 'effect';
import { Command, Component, Subscription, UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlHead } from 'effect/ui/html';
import type messages from '#/_locales/en/messages.json';
import { optionColors } from '#/options/colors';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/reset.css';
import '@rasm/web-ui/styles/base.css';
import '@rasm/web-ui/styles/parts.css';
import '@rasm/web-ui/styles/input.css';

// --- [TYPES] ---------------------------------------------------------------------------

const Name = Schema.Literals(Struct.keys(optionColors.schema.fields));
const Msg = UiSchema.TaggedEnum({ Stored: { colors: optionColors.schema }, ...Struct.Record(['Picked', 'Committed'], { name: Name, value: Schema.String }), Reset: {}, Refused: { name: Name } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const getMessage = (key: keyof typeof messages): string => browser.i18n.getMessage(key);

const Write = Command.make('Options.write', { args: { name: Name, value: Schema.optionalKey(Schema.String) } }, ({ name, value }) =>
    (value === undefined ? optionColors.remove() : optionColors.set({ [name]: value })).pipe(
        Effect.as(Component.noop),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => Msg.Refused({ name })),
    ),
);

const storedColors = Subscription.make(
    'storedColors',
    optionColors.values.pipe(
        Stream.map((colors) => Msg.Stored({ colors })),
        Stream.catchCause((cause) => Stream.fromEffectDrain(Effect.logWarning(cause))),
    ),
);

// --- [COMPONENT]

const Options = Html.component({ name: 'Options', props: optionColors.schema, model: Schema.Struct({ ...Struct.Record(['stored', 'draft'], optionColors.schema), refused: Schema.NullOr(Name) }), message: Msg }).make({
    init: ({ props }) => ({ stored: props, draft: props, refused: null }),
    head: () => (browser.extension.inIncognitoContext ? [HtmlHead.htmlData('data-scheme', 'dark')] : []),
    subscriptions: () => [storedColors],
    update: {
        Stored: ($, { colors }) => $.evolve({ stored: colors, draft: colors }),
        Picked: ($, { name, value }) => $.evolve({ draft: { ...$.model.draft, [name]: value }, refused: null }),
        Committed: ($, { name, value }) => $.run(Write.make({ name, value })),
        Reset: ($) => $.evolve({ refused: null }).run(Write.make({ name: 'accent' })),
        Refused: ($, { name }) => $.evolve({ draft: $.model.stored, refused: name }),
    },
    view: (h, { draft, refused }) =>
        Part(h.main, 'card', { density: 'compact', variant: 'plain' }).children(
            Part(h.div, 'stack', { axis: 'inline', align: 'start' }).children(
                Name.literals.map((name) =>
                    InputField(h, { key: name, label: getMessage(name), labelElement: 'label', hasFrame: true, filled: true, size: 's', trailing: Part(h.code, 'code').attr('dir', 'ltr').children(draft[name].toUpperCase()), errors: refused === name ? [getMessage('color_unsaved')] : [] }, (field) =>
                        field.control(
                            h.input
                                .attr('type', 'color')
                                .value(draft[name])
                                .on('input', ({ value }) => Msg.Picked({ name, value }))
                                .on('change', ({ value }) => Msg.Committed({ name, value })),
                        ),
                    ),
                ),
            ),
            Part(h.div, 'stack', { axis: 'inline' }).children(Part(h.button, 'button', { size: 's' }).attr('type', 'button').on('click', Msg.Reset()).children(getMessage('reset'))),
        ),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

optionColors.get.pipe(
    Effect.flatMap((colors) => BrowserHost.mountEffect(Options, colors, document.body)),
    Effect.andThen(Effect.never),
    runPage,
);
