import { CodeDiff } from '@rasm/web-ui/code/diff';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { codeLayer } from '#/code/grammars';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ LinePressed: { address: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const ReviewedChange = Html.component({ name: 'ReviewedChange', props: Schema.Struct({ before: Schema.String, after: Schema.String, layout: Schema.Literals(['unified', 'split']) }), model: Schema.Struct({ address: Schema.String }), message: Message }).make({
    init: () => ({ address: '' }),
    update: { LinePressed: ($, { address }) => $.set({ address }) },
    view: (h, { address: pressedAddress }) => {
        const { before, after, layout } = h.props;
        const formatAddress = ({ side, line }: { readonly side: string; readonly line: number }) => `${side} ${line}`;
        return CodeDiff(h, {
            label: 'total.ts',
            language: 'typescript',
            before,
            after,
            context: 1,
            layout,
            onLinePress: (address) => Message.LinePressed({ address: formatAddress(address) }),
            renderAnnotation: (address) => (formatAddress(address) === pressedAddress ? h.p.attr('role', 'note').children(`Note on ${pressedAddress}`) : undefined),
        });
    },
});

const DecisionMessage = UiSchema.TaggedEnum({ Decided: { before: Schema.String, after: Schema.String, isKept: Schema.Boolean, remainingCount: Schema.Natural } });

const DecidedChange = Html.component({ name: 'DecidedChange', props: Schema.Struct({ before: Schema.String, after: Schema.String, layout: Schema.Literals(['unified', 'split']) }), model: Schema.Struct({ before: Schema.String, after: Schema.String, decision: Schema.String }), message: DecisionMessage }).make({
    init: ({ props: { before, after } }) => ({ before, after, decision: '' }),
    update: { Decided: ($, { before, after, isKept, remainingCount }) => $.set({ before, after, decision: `${isKept ? 'kept' : 'undone'}, ${remainingCount} left` }) },
    view: (h, { before, after, decision }) =>
        h.div.children(
            CodeDiff(h, { label: 'total.ts', language: 'typescript', before, after, context: 1, layout: h.props.layout, onDecide: DecisionMessage.Decided }),
            h.output.attr('aria-label', 'Decision').children(decision),
            h.output.attr('aria-label', 'Before').children(before),
            h.output.attr('aria-label', 'After').children(after),
        ),
});

const lines = Array.from({ length: 24 }, (_, index) => `const value${index + 1} = ${index + 1};`);

const before = lines.join('\n');

const after = lines.toSpliced(11, 1, 'const value12 = 120;', 'const extra = true;').join('\n');

const editedLines = lines.flatMap((line, index) => (index === 19 ? [] : [index === 2 ? 'const value3 = 33;' : line, ...(index === 10 ? ['const extra = true;'] : [])]));

const edited = [...editedLines.slice(0, -1), 'const last = 0;', ''].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

const DiffCases = {
    ...Case.make(ReviewedChange, { joined: { props: { before, after, layout: 'unified' }, layer: codeLayer }, beside: { props: { before, after, layout: 'split' }, layer: codeLayer } } as const),
    ...Case.make(DecidedChange, { decided: { props: { before, after: edited, layout: 'unified' }, layer: codeLayer }, decidedBeside: { props: { before, after: edited, layout: 'split' }, layer: codeLayer } } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { after, before, DiffCases };
