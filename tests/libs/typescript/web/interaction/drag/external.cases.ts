import { ExternalDrop } from '@rasm/web-interaction/drag/external';
import { Option, Record, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: ExternalDrop.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const DrawingIntake = Html.component({ name: 'DrawingIntake', props: ExternalDrop.Args, model: Schema.Struct({ over: Schema.String, taken: Schema.String, left: Schema.String, surplus: Schema.String }), message: Message }).make({
    init: () => ({ over: '', taken: '', left: '', surplus: '' }),
    update: {
        Reported: ($, { event }) =>
            ExternalDrop.Event.match(event, {
                Targeted: ({ count }) => $.evolve({ over: Option.match(count, { onNone: () => 'files', onSome: (files) => `${files} files` }) }),
                Exited: () => $.evolve({ over: '' }),
                Received: ({ files, items, rejected, surplus, unreadable }) => $.evolve({ taken: [...files.map(({ path }) => path), ...items.flatMap(Record.values)].toSorted().join(' '), left: [...rejected, ...unreadable].toSorted().join(' '), surplus: surplus.join(' ') }),
            }),
    },
    view: (h, { over, taken, left, surplus }) =>
        h.div.children(
            h.section
                .attr('data-testid', 'intake')
                .style({ inlineSize: '320px', blockSize: '160px', outline: over === '' ? '1px dashed' : '3px solid highlight' })
                .onMount(ExternalDrop(h.props).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(h.p.key(over).children(over === '' ? 'Drop drawings here' : `Let go of ${over}`)),
            h.output.attr('aria-label', 'Over').children(over),
            h.output.attr('aria-label', 'Taken').children(taken),
            h.output.attr('aria-label', 'Left out').children(left),
            h.output.attr('aria-label', 'Too many').children(surplus),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ExternalDropCases = Case.make(DrawingIntake, {
    any: { props: {} },
    pictures: { props: { accept: ['image/*', '.dwg'], multiple: false } },
    folders: { props: { accept: ['.ts'], directories: true } },
    disabled: { props: { disabled: true } },
    links: { props: { accept: ['text/uri-list'], operation: 'link' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExternalDropCases };
