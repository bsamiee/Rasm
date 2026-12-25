import { FilePromise } from '@rasm/web-interaction/drag/file-promise';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const DrawingLink = Html.component({ name: 'DrawingLink', props: Schema.Struct({ promise: FilePromise, base: Schema.String }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { promise, base } = h.props;
        return h.a.attrs({ href: promise.url, download: promise.name }).draggable(promise.data(base), { effectAllowed: 'copy' }).children(promise.name);
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FilePromiseCases = Case.make(DrawingLink, { plan: { props: { promise: FilePromise.make({ name: 'Plan 1.2.pdf', type: 'application/pdf', url: '../files/plan.pdf?v=2' }), base: 'https://drawings.example/projects/tower/' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FilePromiseCases };
