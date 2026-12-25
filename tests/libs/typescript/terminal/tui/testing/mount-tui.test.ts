import { OpenTui } from '@effect/ui-opentui';
import { assert, describe, it } from '@effect/vitest';
import { mountTui } from '@rasm/tui/testing/mount-tui';
import { Effect, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const STAGE = { width: 30, height: 4, theme: { depth: 24 } } as const;

const Draft = OpenTui.component({ name: 'Draft', props: Schema.Struct({ label: Schema.String }), model: Schema.String, message: Schema.String }).make({
    init: () => '',
    update: (_, text) => text,
    view: (h, text) =>
        h.box.style({ flexDirection: 'column' }).children(
            h.input
                .style({ width: 20 })
                .focused(true)
                .value(text)
                .on('input', ({ value }) => value),
            h.box
                .style({ width: 12, height: 1 })
                .on('mousedown', 'clicked')
                .children(h.text(`${h.props.label}:${text}`)),
        ),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('mountTui', () => {
    it.live(
        'keeps the focused draft through a resize and dispatches clicks through the empty overlay host',
        Effect.fnUntraced(function* () {
            const { frame, spans, type, paste, resize, click } = yield* mountTui(Draft, { label: 'Note' }, STAGE);
            yield* type('ab');
            yield* paste('cd');
            yield* resize(50, 6);
            const { cols, rows } = yield* spans;
            assert.deepStrictEqual([cols, rows], [50, 6]);
            assert.include(yield* frame, 'Note:abcd');
            yield* click(1, 1);
            assert.include(yield* frame, 'Note:clicked');
        }),
    );
});
