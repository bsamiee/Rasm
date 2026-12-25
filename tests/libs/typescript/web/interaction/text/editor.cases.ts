import { TextEditor } from '@rasm/web-interaction/text/editor';
import { TokenText } from '@rasm/web-interaction/text/token-text';
import { Array, Effect, Number, Option, Schema, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const people = [
    { type: 'person', value: 'ada', label: 'Ada', description: 'person', source: '@ada' },
    { type: 'person', value: 'alan', label: 'Alan', description: 'person', source: '@alan' },
];

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: TextEditor.Event }, Asked: {} });

const Model = Schema.Struct({ value: TokenText, selection: TokenText.Span, query: Schema.NullOr(Schema.Struct({ text: Schema.String, start: Schema.Natural, end: Schema.Natural, below: Schema.Boolean })), index: Schema.Natural, sent: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const spend = (work: number) => Number.sumAll(Array.makeBy(work, Math.sqrt));

const findPeople = (query: string) => people.filter(({ value }) => value.startsWith(query));

const offered = ({ query }: typeof Model.Type) => (query === null ? [] : findPeople(query.text));

// --- [FIXTURES] ------------------------------------------------------------------------

const Load = Mount.make('Load', { args: Schema.Struct({ work: Schema.Natural }) }, (_, { work }) => (work === 0 ? Effect.never : Effect.forever(Effect.sync(() => spend(work / 10)))));

const MessageDraft = Html.component({ name: 'MessageDraft', props: Schema.Struct({ ...Struct.omit(TextEditor.Args.fields, ['hasSuggestions']), limit: Schema.optional(Schema.Natural), work: Schema.optional(Schema.Natural) }), model: Model, message: Message }).make({
    init: ({ props: { value } }) => ({ value, selection: { start: value.length, end: value.length }, query: null, index: 0, sent: [] }),
    update: {
        Asked: ($) => $.evolve({ value: $.model.value.replace($.model.selection, TokenText.of('@')) }),
        Reported: ($, { event }) =>
            TextEditor.Event.match(event, {
                Edited: ({ by, value, selection }) => (value.length > ($.props.limit ?? value.length) ? $.model : $.evolve({ value: by === 'typing' ? TokenText.of(...value.parts.map((part) => (typeof part === 'string' ? part.replaceAll(':tada:', '🎉') : part))) : value, selection })),
                Selected: ({ selection }) => $.evolve({ selection }),
                Matched: ({ match }) => $.evolve({ index: 0, query: Option.match(match, { onNone: () => null, onSome: ({ query, start, end, place }) => ({ text: query, start, end, below: place.y >= 0 && place.height > 0 }) }) }),
                Stepped: ({ by }) => $.evolve({ index: ($.model.index + by + offered($.model).length) % offered($.model).length }),
                Chosen: ({ match, keepQuery }) => {
                    const { index, value } = $.model;
                    const person = findPeople(match.query)[index];
                    return person === undefined ? $.model : $.evolve({ value: value.replace(match, TokenText.of(person, keepQuery ? ` @${match.query}` : ' ')) });
                },
                Submitted: () => $.evolve({ sent: [...$.model.sent, $.model.value.label], value: TokenText.of() }),
                Received: ({ files, items, selection }) =>
                    $.evolve({ value: $.model.value.replace(selection, TokenText.of(...files.map(({ name }) => ({ type: 'file', value: name, label: name })), ...items.flatMap(({ 'application/x.sheet': sheet }) => (sheet === undefined ? [] : [{ type: 'sheet', value: sheet, label: sheet }])))) }),
            }),
    },
    view: (h, model) => {
        const { value, query, index, sent, selection } = model;
        const { limit: _, work = 0, ...args } = h.props;
        return h.div
            .attr('data-spent', `${spend(work)}`)
            .onMount(Load({ work }))
            .children(
                h.div
                    .attrs({ role: 'textbox', tabindex: '0', 'aria-label': 'Message', 'aria-multiline': h.props.multiline === false ? 'false' : 'true' })
                    .style({ width: '320px', height: h.props.multiline === false ? '20px' : '100px', font: '16px / 20px monospace', whiteSpace: h.props.multiline === false ? 'pre' : 'pre-wrap', overflow: 'auto' })
                    .onMount(TextEditor({ ...args, value, hasSuggestions: offered(model).length > 0 }).pipe(Mount.map((event) => Message.Reported({ event })))),
                h.button
                    .on('mousedown', () => undefined, { preventDefault: 'always' })
                    .on('click', Message.Asked())
                    .children('Mention'),
                h.button
                    .on('mousedown', () => undefined, { preventDefault: 'always' })
                    .on('click', Message.Reported({ event: TextEditor.Event.Submitted() }))
                    .children('Send'),
                h.p('Sheet notes'),
                h.output.attr('aria-label', 'Value').children(Schema.encodeSync(TokenText.Markup)(value)),
                h.output.attr('aria-label', 'Selection').children(`${selection.start}-${selection.end}`),
                h.output.attr('aria-label', 'Offered').children(
                    offered(model)
                        .map((person, at) => `${at === index ? '*' : ''}${person.label}`)
                        .join(' '),
                ),
                h.output.attr('aria-label', 'Query').children(query === null ? 'none' : `${query.text} ${query.below ? 'placed' : 'lost'}`),
                h.output.attr('aria-label', 'Sent').children(sent.join(' | ')),
            );
    },
});

const triggers = [{ sign: '@' }];

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorCases = Case.make(MessageDraft, {
    empty: { props: { value: TokenText.of(), triggers, submitKey: 'Enter' } },
    plain: { props: { value: TokenText.of() } },
    limited: { props: { value: TokenText.of(), limit: 3, work: 1_000_000 } },
    busy: { props: { value: TokenText.of(), triggers, work: 1_000_000 } },
    confirmed: { props: { value: TokenText.of(), submitKey: 'Mod+Enter' } },
    addressed: { props: { value: TokenText.of('Ask ', people[0] ?? '', ' about it'), triggers } },
    selecting: { props: { value: TokenText.of('Ask ', people[0] ?? ''), tokenDeletion: 'select' } },
    reverting: { props: { value: TokenText.of('Ask ', people[0] ?? ''), tokenDeletion: 'revert', triggers } },
    singleLine: { props: { value: TokenText.of(), multiline: false } },
    receiving: { props: { value: TokenText.of('See '), accept: ['Files', 'application/x.sheet'] } },
    readOnly: { props: { value: TokenText.of('Ask ', people[0] ?? ''), readOnly: true } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorCases };
