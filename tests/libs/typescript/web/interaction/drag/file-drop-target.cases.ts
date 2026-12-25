import { FileDropTarget } from '@rasm/web-interaction/drag/file-drop-target';
import { Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: FileDropTarget.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const DrawingIntake = Html.component({ name: 'DrawingIntake', props: FileDropTarget.Args, model: Schema.Struct({ over: Schema.String, taken: Schema.String, left: Schema.String, surplus: Schema.String }), message: Message }).make({
    init: () => ({ over: '', taken: '', left: '', surplus: '' }),
    update: {
        Reported: ($, { event }) =>
            FileDropTarget.Event.match(event, {
                Targeted: ({ count }) => $.evolve({ over: Option.match(count, { onNone: () => 'files', onSome: (files) => `${files} files` }) }),
                Left: () => $.evolve({ over: '' }),
                Dropped: ({ files, refused, surplus, unreadable }) =>
                    $.evolve({
                        taken: files
                            .map(({ path }) => path)
                            .toSorted()
                            .join(' '),
                        left: [...refused, ...unreadable].toSorted().join(' '),
                        surplus: surplus.join(' '),
                    }),
            }),
    },
    view: (h, { over, taken, left, surplus }) =>
        h.div.children(
            h.section
                .attr('data-testid', 'intake')
                .style({ inlineSize: '320px', blockSize: '160px', outline: over === '' ? '1px dashed' : '3px solid highlight' })
                .onMount(FileDropTarget(h.props).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(h.p.children('Drop drawings here')),
            h.output.attr('aria-label', 'Over').children(over),
            h.output.attr('aria-label', 'Taken').children(taken),
            h.output.attr('aria-label', 'Left out').children(left),
            h.output.attr('aria-label', 'Too many').children(surplus),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FileDropTargetCases = Case.make(DrawingIntake, { any: { props: {} }, pictures: { props: { accept: ['image/*', '.dwg'], multiple: false } }, folders: { props: { accept: ['.ts'], directories: true } }, disabled: { props: { disabled: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FileDropTargetCases };
