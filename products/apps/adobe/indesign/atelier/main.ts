import { events } from '@rasm/indesign/events/listeners';
import { adjust, call, change, findChange, font, fontSource, inspect, kerns, preflight, render, runs, typeset } from '@rasm/indesign/requests/handlers';
import { Adjust, Call, Change, FindChange, Inspect, Preflight, Typeset } from '@rasm/indesign/requests/records';
import { InDesign } from '@rasm/indesign/scripting/application';
import { read } from '@rasm/indesign/scripting/properties';
import { suppressDialogs } from '@rasm/indesign/scripting/script-preferences';
import { STYLISTIC_TAGS } from '@rasm/indesign/text/features';
import { adjust as adjustText } from '@rasm/indesign/text/kerning';
import type { KerningDeltas } from '@rasm/indesign/text/records';
import { textOf } from '@rasm/indesign/text/runs';
import { TextSettings } from '@rasm/indesign/text/settings';
import { workspace } from '@rasm/indesign/workspace/menus';
import { toolbar } from '@rasm/indesign/workspace/toolbar';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { PeerTools } from '@rasm/mcp/peer-tools';
import { HostError } from '@rasm/object-model/host-error';
import { TextStyle } from '@rasm/typography/style/text';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Spectrum } from '@rasm/uxp/spectrum';
import { Array, Cause, Effect, Function, flow, Layer, Match, Number, Option, Record, Result, Schema, Scope, Semaphore, Stream, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type Deltas = typeof KerningDeltas.Type;
type Requested = Option.Option<typeof TextStyle.Partial.Type>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHORTCUT_MULTIPLE = 5;

// --- [MODELS] --------------------------------------------------------------------------

class Steps extends Schema.Opaque<Steps>()(Schema.Struct({ kerning: TextSettings.thousandths, baselineShift: Schema.Finite })) {}
const isElongated = TextStyle.fields.kashida.schema.elongated;

// --- [OPERATIONS] ----------------------------------------------------------------------

const typesetSelection = (settings: Requested) => Effect.flatMap(InDesign.selection.pipe(Effect.flatMap(textOf)), (text) => Option.match(settings, { onNone: () => TextSettings.read(text), onSome: (requested) => TextSettings.change(text, requested) }));
const nudge = Effect.fnUntraced(function* (deltas: Option.Option<(steps: Steps) => Deltas>, multiple: number) {
    const [{ app, owning }, item, delta] = yield* Effect.all([InDesign, InDesign.selection, Effect.fromOption(deltas)]);
    const styled = yield* Effect.fromOption(Option.liftPredicate(item, owning('textStyleRanges')), () => new Cause.NoSuchElementError(`text style range in selection ${item.toSpecifier()}`));
    const steps = yield* read(Steps, 'text preferences', () => ({ kerning: multiple * app.textPreferences.kerningKeyIncrement, baselineShift: (multiple * app.textPreferences.baselineShiftKeyIncrement) / styled.textStyleRanges.firstItem().pointSize }));
    yield* Effect.flatMap(textOf(item), (text) => adjustText(text, delta(steps)));
    return Option.none();
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const [host, permit] = Effect.runSync(Effect.all([InDesign.make, Semaphore.make(1)]));
const hosted = Effect.provideService(InDesign, host);
const scripting = Semaphore.takeScoped(permit, 1).pipe(Effect.andThen(suppressDialogs), hosted);
const runScript = <A, E, R>(effect: Effect.Effect<A, E, R>) => hosted(Effect.scopedWith((scope) => scripting.pipe(Scope.provide(scope), Effect.andThen(effect))));
const documentEvents = events(({ app, Document }) => [app, [Document.AFTER_OPEN, Document.AFTER_SAVE, Document.BEFORE_CLOSE]]).pipe(
    Stream.filterMap(({ eventType, target }) => (host.document(target) ? Result.succeed({ name: eventType, target: Option.some(target.toSpecifier()), detail: Option.none() }) : Result.failVoid)),
    Stream.provideService(InDesign, host),
);
const source = InterfaceDescription.merge(InterfaceDescription.fromToolbar(toolbar), workspace);
const described = InterfaceDescription.serve({ describe: flow(source.describe, hosted), operate: flow(source.operate, hosted), pointer: Stream.provideService(source.pointer, InDesign, host) });
const application = Effect.tryPromise({ try: () => host.app.fullName, catch: HostError.refused('application fullName') }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(UxpHost.Application)), Effect.map(Struct.get('url')));
const panel = Effect.fnUntraced(function* (root: HTMLElement, fork: <A, X>(work: Effect.Effect<A, X, UxpPlugin>) => void) {
    const mode = Spectrum.picker(
        'Mode',
        Record.toEntries({
            Marks: { horizontal: ({ kerning }) => ({ marks: { x: kerning, y: 0 } }), vertical: ({ kerning }) => ({ marks: { x: 0, y: kerning } }) },
            Kerning: { horizontal: ({ kerning }) => ({ kerning }), vertical: ({ baselineShift }) => ({ baselineShift }) },
            Tracking: { horizontal: ({ kerning }) => ({ tracking: kerning }), vertical: ({ baselineShift }) => ({ baselineShift }) },
        } as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, (steps: Steps) => Deltas>>),
    );
    const elongation = Spectrum.picker(
        'Elongation',
        Array.map(Struct.keys(TextStyle.fields.kashida.schema.cases), (tag) => [tag, tag] as const),
    );
    const width = Spectrum.picker<number>('Width', Record.toEntries(Struct.omit(TextSettings.kashidaWidths, ['None'])));
    const sets = Array.map(STYLISTIC_TAGS, (tag) => [tag, Spectrum.element('sp-checkbox', { textContent: tag })] as const);
    const buttons = Record.collect({ '←': { axis: 'horizontal', sign: -1 }, '→': { axis: 'horizontal', sign: 1 }, '↑': { axis: 'vertical', sign: 1 }, '↓': { axis: 'vertical', sign: -1 } } as const, (textContent, arrow) => [arrow, Spectrum.element('sp-action-button', { quiet: true, textContent })] as const);
    const groups = { Nudge: [mode.element, ...Array.map(buttons, ([, button]) => button)], Kashida: [elongation.element, width.element], 'Stylistic sets': Array.map(sets, ([, box]) => box) };
    const inputs = Array.flatten(Record.values(groups));
    const disableInputs = (controls: readonly (typeof inputs)[number][]) =>
        inputs.forEach((input) => {
            Object.assign(input, { disabled: controls.includes(input) });
        });
    const displaySettings = ({ kashida, features }: TextStyle) =>
        Effect.sync(() => {
            disableInputs(isElongated(kashida) ? [] : [width.element]);
            elongation.select(kashida._tag);
            if (isElongated(kashida)) {
                width.select(kashida.lower);
            }
            sets.forEach(([tag, box]) => {
                Object.assign(box, { checked: Option.exists(Record.get(features, tag), Number.isGreaterThan(0)) });
            });
        });
    const applySettings = <E>(requested: Effect.Effect<Requested, E, InDesign>) => requested.pipe(Effect.flatMap(typesetSelection), runScript, Effect.flatMap(displaySettings));
    const refresh = () => fork(applySettings(Effect.succeedNone).pipe(Effect.onError(Function.constant(Effect.sync(() => disableInputs(inputs)))), Effect.catchTag('Unmatched', Function.constant(Effect.void))));
    const act = flow(applySettings, Effect.onError(Function.constant(Effect.sync(refresh))), fork);
    const readKashida = ({ kashida }: TextStyle) =>
        Option.map(Option.all([elongation.read(), width.read()]), ([tag, lower]) => ({
            kashida: Match.value(tag).pipe(
                Match.when('None', () => TextStyle.fields.kashida.schema.cases.None.make({})),
                Match.orElse((stretch) => TextStyle.fields.kashida.schema.cases[stretch].make({ ...(isElongated(kashida) ? Struct.omit(kashida, ['_tag']) : {}), lower, upper: lower })),
            ),
        }));
    const reshape = () => Option.none().pipe(typesetSelection, Effect.map(readKashida), act);
    elongation.onChange(reshape);
    width.onChange(reshape);
    sets.forEach(([tag, box]) => box.addEventListener('change', () => act(Effect.succeedSome({ features: { [tag]: box.checked ? 1 : null } }))));
    buttons.forEach(([{ axis, sign }, button]) => button.addEventListener('click', ({ metaKey, ctrlKey }) => act(nudge(Option.map(mode.read(), Struct.get(axis)), sign * (metaKey || ctrlKey ? SHORTCUT_MULTIPLE : 1)))));
    Object.assign(root, { textContent: '' });
    root.append(...Record.collect(groups, (textContent, children) => Spectrum.element('div', {}, Spectrum.element('sp-detail', { textContent }), ...children)));
    fork(
        Stream.runForEach(
            events(({ app, Application }) => [app, [Application.AFTER_SELECTION_CHANGED, Application.AFTER_SELECTION_ATTRIBUTE_CHANGED, Application.AFTER_CONTEXT_CHANGED]]),
            () => Effect.sync(refresh),
        ).pipe(Effect.provideService(InDesign, host)),
    );
    yield* Effect.sync(refresh);
}, runScript);

const Tools = Toolkit.make(
    Tool.make('read', {
        description: 'Reads an object view with named fields, or collection members with named fields. With no fields, a viewed object reads its collections, another object every field, and a member none. slice cuts members and style runs of text',
        parameters: Inspect,
        success: Inspect.Result,
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step. One refused field rolls back the step, and the failure names each refused field by path', parameters: Change, success: Change.Result, failure: UxpPeer.Failure }),
    Tool.make('call', { description: 'Calls an object or collection method (add, remove, place, exportFile) in one undo step. atelier://object-model/indesign/{name} lists its parameters', parameters: Call, success: Call.Result, failure: UxpPeer.Failure }),
    Tool.make('find_change', {
        description: 'Finds matches and, when change is given, changes each in one undo step, with preferences reset before and restored after. scope takes a document, story, text, or page item, the current document when absent. slice cuts listed matches',
        parameters: FindChange,
        success: FindChange.Result,
        failure: UxpPeer.Failure,
    }),
    Tool.make('adjust', { description: 'Adds kerning, tracking, baseline shift, or mark offsets in one undo step. Text defaults refuse kerning', parameters: Adjust, success: Adjust.Result, failure: UxpPeer.Failure }),
    Tool.make('preflight', {
        description: 'Reads preflight issues per document, every open one with live preflight on when document is absent. With no profile, finished live results return at once, else a run under the live or working profile waits for its end',
        parameters: Preflight,
        success: Preflight.Result,
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
);

UxpPlugin.serve({
    layer: UxpPlugin.dial({
        application,
        group: UxpPeer.Render.merge(Typeset.Rpcs, InterfaceDescription.Rpcs, PeerTools.Rpcs),
        handlers: Layer.mergeAll(
            PeerTools.toLayer(Tools).pipe(Layer.provide(Tools.toLayer({ read: flow(inspect, hosted), change: flow(change, hosted), call: flow(call, hosted), find_change: flow(findChange, hosted), adjust: flow(adjust, hosted), preflight: flow(preflight, hosted) }))),
            UxpPeer.Render.toLayer({ render: ({ target }) => hosted(UxpHost.renderFile((file) => render(target, file.nativePath))) }),
            Typeset.Rpcs.toLayer({ runs: flow(runs, hosted), kerns: flow(kerns, hosted), typeset: flow(typeset, hosted), font: flow(font, hosted), fontSource: flow(fontSource, hosted) }),
            described.handlers,
        ),
        events: Stream.merge(documentEvents, described.pointer),
        dialogs: scripting,
    }),
    panels: { typesetting: panel },
});
