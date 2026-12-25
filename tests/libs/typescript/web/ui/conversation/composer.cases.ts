import { Composer } from '@rasm/web-ui/conversation/composer';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Predicate, Schema } from 'effect';
import { Prompt } from 'effect/ai';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Draft = Schema.Array(Prompt.UserMessagePart);

const Message = UiSchema.TaggedEnum({ Wrote: { draft: Draft }, Sent: { draft: Draft }, Stopped: {}, Accepted: { text: Schema.String, isWhole: Schema.Boolean }, Refused: {}, Started: {}, Ended: { cancelled: Schema.Boolean } });

const Props = Schema.Struct({ busy: Schema.optionalKey(Schema.Boolean), completion: Schema.optionalKey(Schema.String), voice: Schema.optionalKey(Schema.Boolean), accept: Schema.optionalKey(Schema.Array(Schema.String)) });

// --- [FIXTURES] ------------------------------------------------------------------------

const people = [
    { id: 'ada', label: 'Ada', description: 'Structure' },
    { id: 'adam', label: 'Adam Ásgeirsson', description: 'Lighting' },
    { id: 'zoe', label: 'Zoe', description: 'Site' },
    { id: 'ali', label: 'علی رضایی', description: 'Models' },
    ...Array.makeBy(40, (index) => ({ id: `guest-${index}`, label: `Guest ${index}` })),
];

const describeText = (part: Prompt.TextPart) => (Predicate.hasProperty(part.options, 'mention') ? `<${part.text}>` : part.text);

const summary = (draft: typeof Draft.Type) => draft.map((part) => (part.type === 'file' ? `[${part.fileName ?? ''}]` : describeText(part))).join('|');

const Desk = Html.component({ name: 'ComposerDesk', props: Props, model: Schema.Struct({ draft: Draft, completion: Schema.String, listening: Schema.Boolean, lastEvent: Schema.String }), message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: ({ props: { completion = '' } }) => ({ draft: [], completion, listening: false, lastEvent: '' }),
    update: {
        Wrote: ($, { draft }) => $.evolve({ draft }),
        Sent: ($, { draft }) => $.evolve({ draft: [], lastEvent: `sent ${summary(draft)}` }),
        Stopped: ($) => $.evolve({ lastEvent: 'stopped' }),
        Accepted: ($, { text, isWhole }) => $.evolve({ completion: isWhole ? '' : $.model.completion.slice(text.length), lastEvent: `accepted ${isWhole}` }),
        Refused: ($) => $.evolve({ completion: '', lastEvent: 'refused' }),
        Started: ($) => $.evolve({ listening: true, lastEvent: 'started' }),
        Ended: ($, { cancelled }) => $.evolve({ listening: false, lastEvent: `ended ${cancelled}` }),
    },
    view: (h, { draft, completion, listening, lastEvent }) =>
        h.div
            .style({ inlineSize: '600px', paddingBlockStart: '300px' })
            .children(
                Composer(h, {
                    label: 'Ask the agent',
                    value: draft,
                    onUpdate: (next) => Message.Wrote({ draft: next }),
                    onSend: (sent) => Message.Sent({ draft: sent }),
                    busy: h.props.busy ?? false,
                    onStop: Message.Stopped(),
                    queuedDrafts: h.props.busy === true ? [[Prompt.textPart({ text: 'And then this' })], [Prompt.filePart({ data: new Uint8Array(1), fileName: 'roof.txt', mediaType: 'text/plain' })]] : [],
                    mentions: { '@': people },
                    attachments: h.props.accept === undefined ? {} : { accept: h.props.accept },
                    ...(completion !== '' && { completion: { text: completion, onAccept: Message.Accepted, onDismiss: Message.Refused() } }),
                    ...(h.props.voice === true && { voice: { isListening: listening, level: 0.5, onStart: Message.Started(), onEnd: Message.Ended } }),
                }),
                h.output.attr('aria-label', 'Draft').children(summary(draft)),
                h.output.attr('aria-label', 'Last event').children(lastEvent),
            ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ComposerCases = Case.make(Desk, { idle: { props: {} }, textFiles: { props: { accept: ['text/*'] } }, busy: { props: { busy: true } }, completing: { props: { completion: ' the north facade' } }, voice: { props: { voice: true } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ComposerCases };
