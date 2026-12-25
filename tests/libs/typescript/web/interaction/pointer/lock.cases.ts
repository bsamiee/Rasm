import { PointerLock } from '@rasm/web-interaction/pointer/lock';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: PointerLock.Event }, Turned: { locked: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const ModelView = Html.component({ name: 'ModelView', model: Schema.Struct({ locked: Schema.Boolean, log: Schema.Array(Schema.String), travel: Schema.Finite }), message: Message }).make({
    init: () => ({ locked: false, log: [], travel: 0 }),
    update: {
        Turned: ($, { locked }) => $.evolve({ locked }),
        Reported: ($, { event }) =>
            PointerLock.Event.match(event, {
                Locked: () => $.evolve({ log: [...$.model.log, 'locked'] }),
                Moved: ({ x }) => $.evolve({ travel: (travel) => travel + x }),
                Released: ({ reason }) => $.evolve({ locked: false, log: [...$.model.log, `released ${reason}`] }),
                Refused: ({ name }) => $.evolve({ locked: false, log: [...$.model.log, `refused ${name}`] }),
            }),
    },
    view: (h, { locked, log, travel }) =>
        h.div.children(
            h.div
                .attrs({ role: 'application', 'aria-label': 'Model', tabindex: '0' })
                .style({ inlineSize: '300px', blockSize: '200px', outline: '1px solid' })
                .onMount(PointerLock({ locked }).pipe(Mount.map((event) => Message.Reported({ event }))))
                .on('click', Message.Turned({ locked: !locked })),
            h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
            h.output.attr('aria-label', 'Travel').children(`${travel}`),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PointerLockCases = Case.make(ModelView, { free: {} } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PointerLockCases };
