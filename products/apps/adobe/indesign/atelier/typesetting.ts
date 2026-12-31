import { InDesign } from '@rasm/indesign/application';
import { InDesignText } from '@rasm/indesign/text';
import { TextSettings } from '@rasm/indesign/text-settings';
import { ParagraphStyle } from '@rasm/typesetting/style/paragraph';
import { UxpApplication } from '@rasm/uxp/application';
import { Spectrum } from '@rasm/uxp/spectrum';
import { Array, Cause, Effect, Number, Option, Predicate, Record, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Edit<E extends Error = Error> = (text: InDesignText) => Effect.Effect<TextSettings, E, InDesign>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const typesetting = Effect.fnUntraced(function* (root: HTMLElement) {
    const mode = Spectrum.picker(
        'Mode',
        Record.toEntries({
            Marks: { horizontal: ({ kerning }) => ({ marks: { x: kerning, y: 0 } }), vertical: ({ kerning }) => ({ marks: { x: 0, y: kerning } }) },
            Kerning: { horizontal: ({ kerning }) => ({ kerning }), vertical: ({ baselineShift }) => ({ baselineShift }) },
            Tracking: { horizontal: ({ kerning }) => ({ tracking: kerning }), vertical: ({ baselineShift }) => ({ baselineShift }) },
        } as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, (increments: typeof InDesignText.Increments.Type) => typeof InDesignText.Adjustment.Type>>),
    );

    const elongation = Spectrum.picker(
        'Elongation',
        Array.map(Struct.keys(ParagraphStyle.Kashida.cases), (tag) => [tag, tag] as const),
    );

    const width = Spectrum.picker<number>('Width', Record.toEntries(Struct.omit(TextSettings.kashidaWidths, ['None'])));
    const sets = Array.map(TextSettings.stylisticSets, (tag) => [tag, Spectrum.element('sp-checkbox', { textContent: tag })] as const);
    const buttons = Record.collect({ '←': { axis: 'horizontal', sign: -1 }, '→': { axis: 'horizontal', sign: 1 }, '↑': { axis: 'vertical', sign: 1 }, '↓': { axis: 'vertical', sign: -1 } } as const, (textContent, arrow) => [arrow, Spectrum.element('sp-action-button', { quiet: true, textContent })] as const);

    const groups = { Nudge: [mode.element, ...Array.map(buttons, ([, button]) => button)], Kashida: [elongation.element, width.element], 'Stylistic sets': Array.map(sets, ([, box]) => box) };
    const inputs = Array.flatten(Record.values(groups));

    const disableInputs = (controls: readonly (typeof inputs)[number][]) =>
        inputs.forEach((input) => {
            Object.assign(input, { disabled: controls.includes(input) });
        });

    const selection = UxpApplication.use(({ exclusive }) => exclusive).pipe(Effect.andThen(InDesignText.selected));

    const applySettings = Effect.fnUntraced(function* <E extends Error>(edit: Edit<E>) {
        const {
            paragraph: { kashida },
            character: { features },
        } = yield* selection.pipe(Effect.flatMap(edit), Effect.scoped);

        disableInputs(kashida._tag === 'None' ? [width.element] : []);
        elongation.select(kashida._tag);
        ParagraphStyle.Kashida.matchOrElse(kashida, { None: () => undefined }, ({ lower }) => width.select(lower));
        sets.forEach(([tag, box]) => {
            Object.assign(box, { checked: Option.exists(Record.get(features, tag), Number.isGreaterThan(0)) });
        });
    });

    const refresh = applySettings((text) => text.settings()).pipe(
        Effect.onError(() => Effect.sync(() => disableInputs(inputs))),
        Effect.catchTag('SearchError', () => Effect.void),
        Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), Effect.logError),
        Effect.ignoreCause,
    );

    Object.assign(root, { textContent: '' });
    root.append(...Record.collect(groups, (textContent, children) => Spectrum.element('div', {}, Spectrum.element('sp-detail', { textContent }), ...children)));

    yield* Stream.runForEach(InDesign.useSync(({ app, Application }) => InDesign.listen(app, [Application.AFTER_SELECTION_CHANGED, Application.AFTER_SELECTION_ATTRIBUTE_CHANGED, Application.AFTER_CONTEXT_CHANGED])).pipe(Stream.unwrap, Stream.buffer({ capacity: 1, strategy: 'sliding' })), () => refresh).pipe(
        Effect.forkScoped,
    );

    const changeKashida: Edit = (text) =>
        Option.match(Option.all([elongation.read(), width.read()]), {
            onNone: () => text.settings(),
            onSome: ([tag, lower]) =>
                tag === 'None'
                    ? text.change({ paragraph: { kashida: ParagraphStyle.Kashida.cases.None.make({}) } })
                    : Effect.flatMap(text.settings(), ({ paragraph: { kashida } }) => text.change({ paragraph: { kashida: ParagraphStyle.Kashida.cases[tag].make({ ...(kashida._tag !== 'None' && Struct.omit(kashida, ['_tag'])), lower, upper: lower }) } })),
        });

    const requests: readonly Stream.Stream<Edit>[] = [
        ...Array.map(buttons, ([{ axis, sign }, button]) =>
            Stream.fromEventListener<MouseEvent>(button, 'click').pipe(
                Stream.map(({ metaKey, ctrlKey }): Edit =>
                    Effect.fnUntraced(function* (text: InDesignText) {
                        const makeAdjustment = yield* mode.read().pipe(Option.map(Struct.get(axis)), Effect.fromOption);
                        const increments = yield* text.increments();
                        yield* text.adjust(makeAdjustment(Record.map(increments, (step) => step * sign * (metaKey || ctrlKey ? 5 : 1))));
                        return yield* text.settings();
                    }),
                ),
            ),
        ),
        ...Array.map(sets, ([tag, box]) =>
            Stream.fromEventListener(box, 'change').pipe(
                Stream.map((): Edit => {
                    const value = box.checked ? 1 : null;
                    return (text) => text.change({ character: { features: { [tag]: value } } });
                }),
            ),
        ),
        Stream.as(Stream.merge(elongation.changes, width.changes), changeKashida),
    ];

    yield* Stream.mergeAll(requests, { concurrency: 'unbounded' }).pipe(
        Stream.runForEach((requested) => applySettings(requested).pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError(cause).pipe(Effect.andThen(refresh))))),
        Effect.forkScoped,
    );

    yield* refresh;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { typesetting };
