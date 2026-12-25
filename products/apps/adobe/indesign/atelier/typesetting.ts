import { InDesign } from '@rasm/indesign/application';
import { InDesignText } from '@rasm/indesign/text';
import { TextSettings } from '@rasm/indesign/text-settings';
import { ParagraphStyle } from '@rasm/typesetting/style/paragraph';
import { UxpApplication } from '@rasm/uxp/application';
import { Spectrum } from '@rasm/uxp/spectrum';
import { Array, Cause, Effect, Match, Number, Option, Predicate, Record, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type SettingsChange = Option.Option<typeof InDesignText.Change.Type>;

const isElongated = ParagraphStyle.Kashida.isAnyOf(['Tatweel', 'Stretched']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const typesetSelection = (settings: SettingsChange) => Effect.flatMap(InDesignText.selected, (text) => Option.match(settings, { onNone: () => text.settings(), onSome: (requested) => text.change(requested) }));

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
    const applySettings = <E extends Error>(requested: Effect.Effect<SettingsChange, E, InDesign>) =>
        Effect.scoped(UxpApplication.use(({ exclusive }) => exclusive).pipe(Effect.andThen(requested), Effect.flatMap(typesetSelection))).pipe(
            Effect.flatMap(({ paragraph: { kashida }, character: { features } }) =>
                Effect.sync(() => {
                    disableInputs(isElongated(kashida) ? [] : [width.element]);
                    elongation.select(kashida._tag);
                    [kashida].filter(isElongated).forEach(({ lower }) => {
                        width.select(lower);
                    });
                    sets.forEach(([tag, box]) => {
                        Object.assign(box, { checked: Option.exists(Record.get(features, tag), Number.isGreaterThan(0)) });
                    });
                }),
            ),
        );
    const refresh = applySettings(Effect.succeedNone).pipe(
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
    const requests: readonly Stream.Stream<Effect.Effect<SettingsChange, Error, InDesign>>[] = [
        ...Array.map(buttons, ([{ axis, sign }, button]) =>
            Stream.fromEventListener<MouseEvent>(button, 'click').pipe(
                Stream.map(({ metaKey, ctrlKey }) =>
                    Effect.gen(function* () {
                        const [text, makeAdjustment] = yield* Effect.all([InDesignText.selected, mode.read().pipe(Option.map(Struct.get(axis)), Effect.fromOption)]);
                        const increments = yield* text.increments();
                        yield* text.adjust(makeAdjustment(Record.map(increments, (step) => step * sign * (metaKey || ctrlKey ? 5 : 1))));
                        return Option.none();
                    }),
                ),
            ),
        ),
        ...Array.map(sets, ([tag, box]) => Stream.fromEventListener(box, 'change').pipe(Stream.map(() => Effect.succeedSome({ character: { features: { [tag]: box.checked ? 1 : null } } })))),
        ...Array.map(
            [elongation.changes, width.changes],
            Stream.map(() =>
                Option.none().pipe(
                    typesetSelection,
                    Effect.map(({ paragraph: { kashida } }) =>
                        Option.map(Option.all([elongation.read(), width.read()]), ([tag, lower]) => ({
                            paragraph: {
                                kashida: Match.value(tag).pipe(
                                    Match.when('None', () => ParagraphStyle.Kashida.cases.None.make({})),
                                    Match.orElse((stretch) => ParagraphStyle.Kashida.cases[stretch].make({ ...(isElongated(kashida) && Struct.omit(kashida, ['_tag'])), lower, upper: lower })),
                                ),
                            },
                        })),
                    ),
                ),
            ),
        ),
    ];
    yield* Stream.mergeAll(requests, { concurrency: 'unbounded' }).pipe(
        Stream.runForEach((requested) => applySettings(requested).pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError(cause).pipe(Effect.andThen(refresh))))),
        Effect.forkScoped,
    );
    yield* refresh;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { typesetting };
