import { LocaleKey } from '@rasm/intl/locale-key';
import { EditKeys } from '@rasm/web-interaction/keyboard/edit';
import { Array, Equal, Option, Result, Schema, SchemaIssue } from 'effect';
import { Command, Mount, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { InputField } from '#/input/field';
import type { Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const Root = Html.ref('InlineEdit', 'div');

const Opener = Html.ref('InlineEditOpener', 'button');

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Opened: {}, Updated: { value: Schema.Unknown }, Committed: { value: Schema.Unknown }, Entered: {}, Left: {}, Cancelled: {} });

type Message = typeof Message.Type;

const Model = Schema.Struct({ phase: Schema.Literals(['rest', 'editing', 'sent']), draft: Schema.Unknown, isInvalid: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

const focusField = InputField.Focus.make({ within: Root, path: ['value'] });

const focusOpener = HtmlCommand.Focus.make({ ref: Opener, options: { preventScroll: true } }).pipe(Command.asNoop);

const InlineEdit = {
    of: <A, I>(schema: Schema.Codec<A, I>, input: (h: Localized<Message>, field: InputField<A, Message>) => View.Content<Message>) => {
        const type = Schema.toType(schema);
        const decode = Schema.decodeUnknownResult(type);
        const validValue = Schema.decodeUnknownOption(type);
        const Events = UiSchema.TaggedEnum({ Committed: { value: type, replacing: type } });
        const Editor = Html.component({ name: 'InlineEdit', props: Schema.Struct({ label: Schema.String, value: type, text: Schema.String, busy: Schema.Boolean, refused: Schema.optional(Schema.String) }), model: Model, message: Message, events: Events, reads: { locale: { provider: LocaleKey, optional: true } } }).make(
            {
                init: () => ({ phase: 'rest' as const, draft: undefined, isInvalid: false }),
                update: ($, message) => {
                    const { model, props } = $;
                    const rest = { phase: 'rest', draft: undefined, isInvalid: false } as const;
                    const commit = (value: unknown) =>
                        Result.match(decode(value), {
                            onFailure: () => $.set({ phase: 'editing', draft: value, isInvalid: true }),
                            onSuccess: (next) => (Equal.equals(next, props.value) ? $.set(rest).run(focusOpener) : $.set({ phase: 'sent', draft: next, isInvalid: false }).emit(Events.Committed({ value: next, replacing: props.value }))),
                        });
                    return Message.match(message, {
                        Opened: () => $.set({ phase: 'editing', draft: props.value, isInvalid: false }).run(focusField),
                        Updated: ({ value }) => $.set({ phase: 'editing', draft: value, isInvalid: false }),
                        Committed: ({ value }) => (model.phase === 'editing' ? commit(value) : $.set(model)),
                        Entered: () => (model.phase === 'editing' ? commit(model.draft) : $.set(model)),
                        Left: () => $.set(Equal.equals(model.draft, props.value) ? rest : model),
                        Cancelled: () => $.set(rest).run(focusOpener),
                    });
                },
                view: (h, { phase, draft, isInvalid }) => {
                    const { label, text, busy, refused } = h.props;
                    const open = phase === 'editing' || (phase === 'sent' && (busy || refused !== undefined));
                    const refusals = phase === 'sent' ? Array.fromNullishOr(refused) : [];
                    const errors = isInvalid ? Result.match(decode(draft), { onSuccess: () => [], onFailure: ({ issue }) => formatIssue(issue).issues.map(({ message }) => message) }) : refusals;
                    return h.div
                        .attr('part', 'inlineEdit')
                        .ref(Root)
                        .children(
                            open
                                ? h.div
                                      .key('input')
                                      .onMount(EditKeys().pipe(Mount.map(({ _tag }) => (_tag === 'Reverted' ? Message.Cancelled() : Message.Entered()))))
                                      .children(
                                          input(h, { path: ['value'], label, labelHidden: true, value: Option.getOrNull(validValue(draft)), busy: busy && phase === 'sent', errors, onUpdate: (next) => Message.Updated({ value: next }), onCommit: (next) => Message.Committed({ value: next }), onLeave: Message.Left() }),
                                      )
                                : Button(h, { element: decorate(h.button.key('text').ref(Opener), 'button', { variant: 'ghost' }), onPress: Message.Opened() }).children(h.span.attr('data-visually-hidden', '').children(`${label}, `), text),
                        );
                },
            },
        );
        return <Msg>(
            h: Html.H<Msg>,
            { key, busy = false, onCommit, ...props }: { readonly key?: string | undefined; readonly label: string; readonly value: A; readonly text: string; readonly busy?: boolean | undefined; readonly refused?: string | undefined; readonly onCommit: (change: { readonly value: A; readonly replacing: A }) => Msg },
        ) => Editor(h, { ...(key !== undefined && { key }), props: { ...props, busy }, onEmit: { Committed: onCommit } });
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InlineEdit };
