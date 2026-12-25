import { Move } from '@rasm/web-interaction/pointer/move';
import { EdgeScroll } from '@rasm/web-interaction/scroll/edge';
import { Array, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Style = Schema.Record(Schema.String, Schema.String);

const Message = UiSchema.TaggedEnum({ Passed: { row: Schema.String } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const passes = (node: HTMLElement) => {
    const under = ({ x, y }: { readonly x: number; readonly y: number }) => node.ownerDocument.elementFromPoint(x, y) ?? node;
    return EdgeScroll.stream(node, Move.stream(node, {}), (move) => (Move.Event.guards.Started(move) || Move.Event.guards.Moved(move) ? { x: move.x, y: move.y, over: under(move) } : undefined)).pipe(
        Stream.flatMap((move) => (Move.Event.guards.Moved(move) ? Stream.succeed(Message.Passed({ row: under(move).closest('li')?.textContent ?? '' })) : Stream.empty)),
        Stream.changes,
    );
};

const Passes = Mount.makeStream('Passes', {}, passes);

// --- [FIXTURES] ------------------------------------------------------------------------

const Board = Html.component({ name: 'Board', props: Schema.Struct({ rows: Schema.Int, columns: Schema.Int, dir: Schema.Literals(['ltr', 'rtl']), styles: Schema.Struct({ behind: Style, panel: Style, board: Style, column: Style }) }), model: Schema.Struct({ row: Schema.String }), message: Message }).make({
    init: () => ({ row: '' }),
    update: { Passed: (_, { row }) => ({ row }) },
    view: (h, { row }) => {
        const { rows, columns, dir, styles } = h.props;
        return h.div
            .attr('dir', dir)
            .onMount(Passes())
            .children(
                h.div
                    .attrs({ 'data-testid': 'behind', tabindex: '0' })
                    .style({ overflow: 'auto', blockSize: '380px', ...styles.behind })
                    .children(
                        h.dialog
                            .attrs({ 'data-testid': 'panel', 'aria-label': 'Columns', popover: 'manual' })
                            .style({ position: 'static', margin: '0', padding: '0', border: '0', ...styles.panel })
                            .children(
                                h.div
                                    .attrs({ 'data-testid': 'board', tabindex: '0' })
                                    .style({ display: 'flex', overflow: 'auto', inlineSize: '400px', ...styles.board })
                                    .children(
                                        Array.makeBy(columns, (column) =>
                                            h.ul
                                                .key(`${column}`)
                                                .attrs({ 'data-testid': `column ${column}`, tabindex: '0' })
                                                .style({ flex: '0 0 200px', blockSize: '200px', overflow: 'auto', margin: '0', padding: '0', listStyle: 'none', scrollSnapAlign: 'start', ...styles.column })
                                                .children(Array.makeBy(rows, (at) => h.li.key(`${at}`).style({ blockSize: '40px' }).children(`${column}.${at}`))),
                                        ),
                                    ),
                            ),
                        h.div.style({ blockSize: '1500px' }),
                    ),
                h.output.attr('aria-label', 'Row').children(row),
            );
    },
});

const board = { rows: 30, columns: 6, dir: 'ltr', styles: { behind: {}, panel: {}, board: {}, column: {} } } as const;

const bar = { ...board, rows: 1, columns: 1 };

// --- [COMPOSITION] ---------------------------------------------------------------------

const EdgeScrollCases = Case.make(Board, {
    board: { props: board },
    mirrored: { props: { ...board, dir: 'rtl' } },
    snapping: { props: { ...board, styles: { ...board.styles, board: { scrollSnapType: 'x mandatory' } } } },
    padded: { props: { ...board, styles: { ...board.styles, column: { scrollPaddingBlockEnd: '40%' } } } },
    tall: { props: { ...board, styles: { ...board.styles, behind: { overflow: 'visible' }, column: { blockSize: '900px' } } } },
    placed: { props: { ...bar, styles: { ...board.styles, behind: { position: 'relative' }, panel: { position: 'absolute', inset: 'auto auto 0 0' } } } },
    fixed: { props: { ...bar, styles: { ...board.styles, panel: { position: 'fixed', inset: 'auto auto 0 0' } } } },
    contained: { props: { ...bar, styles: { ...board.styles, behind: { transform: 'translate(0)' }, panel: { position: 'fixed', inset: 'auto auto 0 0' } } } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { EdgeScrollCases };
