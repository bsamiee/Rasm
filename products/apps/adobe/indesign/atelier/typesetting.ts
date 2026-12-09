import { events } from '@rasm/indesign/events';
import type { RequestPayloads } from '@rasm/indesign/requests/payloads';
import { InDesign } from '@rasm/indesign/scripting/application';
import { Properties } from '@rasm/indesign/scripting/properties';
import { adjust } from '@rasm/indesign/text/adjust';
import { TextSettings } from '@rasm/indesign/text/settings';
import type { ObjectModelError } from '@rasm/object-model/errors';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Spectrum } from '@rasm/uxp/spectrum';
import { Array, Cause, Effect, Function, flow, Match, Number, Option, Predicate, Record, Schema, type Scope, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Requested = Option.Option<Parameters<typeof TextSettings.change>[1]>;

// --- [MODELS] --------------------------------------------------------------------------

class Steps extends Schema.Opaque<Steps>()(Schema.Struct({ kerning: TextSettings.thousandths, baselineShift: Schema.Finite })) {}
const isElongated = ParagraphStyle.fields.kashida.schema.elongated;

// --- [OPERATIONS] ----------------------------------------------------------------------

const typesetSelection = (settings: Requested) => Effect.flatMap(InDesign.selection.pipe(Effect.flatMap(InDesign.textOf)), (text) => Option.match(settings, { onNone: () => TextSettings.read(text), onSome: (requested) => TextSettings.change(text, requested) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const typesetting = (dialogs: Effect.Effect<void, ObjectModelError, Scope.Scope | InDesign>) =>
    Effect.fnUntraced(function* (root: HTMLElement, fork: <A, E extends Error>(work: Effect.Effect<A, E, InDesign>) => void) {
        const mode = Spectrum.picker(
            'Mode',
            Record.toEntries({
                Marks: { horizontal: ({ kerning }) => ({ marks: { x: kerning, y: 0 } }), vertical: ({ kerning }) => ({ marks: { x: 0, y: kerning } }) },
                Kerning: { horizontal: ({ kerning }) => ({ kerning }), vertical: ({ baselineShift }) => ({ baselineShift }) },
                Tracking: { horizontal: ({ kerning }) => ({ tracking: kerning }), vertical: ({ baselineShift }) => ({ baselineShift }) },
            } as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, (steps: Steps) => RequestPayloads['Adjust']['deltas']>>),
        );
        const elongation = Spectrum.picker(
            'Elongation',
            Array.map(Struct.keys(ParagraphStyle.fields.kashida.schema.cases), (tag) => [tag, tag] as const),
        );
        const width = Spectrum.picker<number>('Width', Record.toEntries(Struct.omit(TextSettings.kashidaWidths, ['None'])));
        const sets = Array.map(InDesign.stylisticSets, (tag) => [tag, Spectrum.element('sp-checkbox', { textContent: tag })] as const);
        const buttons = Record.collect({ '←': { axis: 'horizontal', sign: -1 }, '→': { axis: 'horizontal', sign: 1 }, '↑': { axis: 'vertical', sign: 1 }, '↓': { axis: 'vertical', sign: -1 } } as const, (textContent, arrow) => [arrow, Spectrum.element('sp-action-button', { quiet: true, textContent })] as const);
        const groups = { Nudge: [mode.element, ...Array.map(buttons, ([, button]) => button)], Kashida: [elongation.element, width.element], 'Stylistic sets': Array.map(sets, ([, box]) => box) };
        const inputs = Array.flatten(Record.values(groups));
        const disableInputs = (controls: readonly (typeof inputs)[number][]) =>
            inputs.forEach((input) => {
                Object.assign(input, { disabled: controls.includes(input) });
            });
        const applySettings = <E extends Error>(requested: Effect.Effect<Requested, E, InDesign>) =>
            Effect.scoped(dialogs.pipe(Effect.andThen(requested), Effect.flatMap(typesetSelection))).pipe(
                Effect.flatMap(({ paragraph: { kashida }, character: { features } }) =>
                    Effect.sync(() => {
                        disableInputs(isElongated(kashida) ? [] : [width.element]);
                        elongation.select(kashida._tag);
                        Option.match(Option.liftPredicate(kashida, isElongated), { onNone: Function.constVoid, onSome: ({ lower }) => width.select(lower) });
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
        const act = <E extends Error>(requested: Effect.Effect<Requested, E, InDesign>) => applySettings(requested).pipe(Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError(cause).pipe(Effect.andThen(refresh))));
        const reshape = () =>
            Option.none().pipe(
                typesetSelection,
                Effect.map(({ paragraph: { kashida } }) =>
                    Option.map(Option.all([elongation.read(), width.read()]), ([tag, lower]) => ({
                        paragraph: {
                            kashida: Match.value(tag).pipe(
                                Match.when('None', () => ParagraphStyle.fields.kashida.schema.cases.None.make({})),
                                Match.orElse((stretch) => ParagraphStyle.fields.kashida.schema.cases[stretch].make({ ...(isElongated(kashida) ? Struct.omit(kashida, ['_tag']) : {}), lower, upper: lower })),
                            ),
                        },
                    })),
                ),
            );
        yield* Effect.acquireRelease(
            Effect.sync(() => elongation.onChange(flow(reshape, act, fork))),
            (unlisten) => Effect.sync(unlisten),
        );
        yield* Effect.acquireRelease(
            Effect.sync(() => width.onChange(flow(reshape, act, fork))),
            (unlisten) => Effect.sync(unlisten),
        );
        Object.assign(root, { textContent: '' });
        root.append(...Record.collect(groups, (textContent, children) => Spectrum.element('div', {}, Spectrum.element('sp-detail', { textContent }), ...children)));
        yield* Stream.runForEach(
            events(({ app, Application }) => [app, [Application.AFTER_SELECTION_CHANGED, Application.AFTER_SELECTION_ATTRIBUTE_CHANGED, Application.AFTER_CONTEXT_CHANGED]]),
            () => refresh,
        ).pipe(Effect.forkScoped);
        yield* Stream.mergeAll(
            [
                ...Array.map(buttons, ([{ axis, sign }, button]) =>
                    Stream.fromEventListener<MouseEvent>(button, 'click').pipe(
                        Stream.map(({ metaKey, ctrlKey }) =>
                            Effect.gen(function* () {
                                const [{ app }, item, delta] = yield* Effect.all([InDesign, InDesign.selection, mode.read().pipe(Option.map(Struct.get(axis)), Effect.fromOption)]);
                                const styled = yield* Effect.fromOption(Option.liftPredicate(item, InDesign.owning('textStyleRanges')), () => new Cause.NoSuchElementError(`text style range in selection ${item.toSpecifier()}`));
                                const multiple = sign * (metaKey || ctrlKey ? 5 : 1);
                                const steps = yield* Properties.read(Steps, 'text preferences', () => ({ kerning: multiple * app.textPreferences.kerningKeyIncrement, baselineShift: (multiple * app.textPreferences.baselineShiftKeyIncrement) / styled.textStyleRanges.firstItem().pointSize }));
                                yield* adjust(yield* InDesign.textOf(item), delta(steps));
                                return Option.none<Option.Option.Value<Requested>>();
                            }),
                        ),
                    ),
                ),
                ...Array.map(sets, ([tag, box]) => Stream.fromEventListener(box, 'change').pipe(Stream.map(() => Effect.succeedSome({ character: { features: { [tag]: box.checked ? 1 : null } } })))),
            ],
            { concurrency: 'unbounded' },
        ).pipe(Stream.runForEach(act), Effect.forkScoped);
        yield* refresh;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { typesetting };
