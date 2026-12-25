import { translate } from '@rasm/intl/translate';
import { ReservedKeys } from '@rasm/web-interaction/keyboard/reserved';
import { areHotkeysEqual, checkHotkey, detectPlatform, findHotkeyConflicts, formatForDisplay, getKeyStateTracker, type Hotkey, HotkeyRecorder, type HotkeyRecorderValidationContext } from '@tanstack/hotkeys';
import { Array, Effect, Formatter, Option, Predicate, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Command, Subscription, UiSchema, View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { X } from 'lucide';
import { decorate } from '#/decorate';
import { Icon } from '#/display/icon';
import { InputField } from '#/input/field';
import type { Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    {
        record: 'Record shortcut',
        press: 'Press keys, or Escape to stop',
        clear: 'Clear shortcut',
        mac: 'Include Command, Control or Option',
        windows: 'Include Control, Alt or the Windows key',
        linux: 'Include Control, Alt or Super',
        rejected: 'This shortcut is not available',
        unreadable: 'This key cannot be recorded',
        browser: 'The browser keeps this shortcut in a tab',
        conflict: (action: string) => `Already used by ${action}`,
    },
    {
        ar: {
            record: 'تسجيل اختصار',
            press: 'اضغط المفاتيح، أو Escape للإيقاف',
            clear: 'مسح الاختصار',
            mac: 'أضف Command أو Control أو Option',
            windows: 'أضف Control أو Alt أو مفتاح Windows',
            linux: 'أضف Control أو Alt أو Super',
            rejected: 'هذا الاختصار غير متاح',
            unreadable: 'لا يمكن تسجيل هذا المفتاح',
            browser: 'يحتفظ المتصفح بهذا الاختصار في علامة التبويب',
            conflict: (action) => `مستخدم بالفعل في ${action}`,
        },
        fa: {
            record: 'ضبط میان‌بر',
            press: 'کلیدها را بزنید، یا Escape برای توقف',
            clear: 'پاک کردن میان‌بر',
            mac: 'Command، Control یا Option را هم بگیرید',
            windows: 'Control، Alt یا کلید Windows را هم بگیرید',
            linux: 'Control، Alt یا Super را هم بگیرید',
            rejected: 'این میان‌بر در دسترس نیست',
            unreadable: 'این کلید ضبط نمی‌شود',
            browser: 'مرورگر این میان‌بر را در زبانه برای خود نگه می‌دارد',
            conflict: (action) => `پیش‌تر برای ${action} به کار رفته است`,
        },
    },
);

const functionKey = /^F\d{1,2}$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Keys = Schema.declare((value): value is Hotkey => (Predicate.isString(value) || (Array.isArray(value) && value.every(Predicate.isString))) && checkHotkey(value), { expected: 'Hotkey' });

const Modifier = Schema.Literals(['Control', 'Alt', 'Shift', 'Meta']);

const Rejection = Schema.Literals(['unmodified', 'rejected', 'unreadable']);

const Events = UiSchema.TaggedEnum({ Recorded: { keys: Keys }, Cleared: {} });

const Message = UiSchema.TaggedEnum({
    ToggledRecording: {},
    StoppedRecording: {},
    Cleared: {},
    ChangedModifiers: { modifiers: Schema.Array(Modifier) },
    ChangedSteps: { steps: Schema.Array(Schema.String) },
    Rejected: { rejection: Rejection },
    Recorded: { keys: Keys, conflictingActions: Schema.Array(Schema.String), isBrowserShortcut: Schema.Boolean },
});

const Options = { maxSteps: Schema.optional(Schema.Int.check(Schema.isGreaterThan(0))), requiresModifier: Schema.optional(Schema.Boolean), reserved: Schema.optional(Schema.Array(Keys)), platform: Schema.optional(Schema.Literals(['mac', 'windows', 'linux'])) };

interface InputShortcut<Msg, R = never> extends InputField<Hotkey, Msg, R>, Schema.Struct.Type<typeof Options> {
    readonly assignments?: Record.ReadonlyRecord<string, Hotkey> | undefined;
    readonly registrationId?: string | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const Control = Html.ref('InputShortcutControl', 'button');

const isRefusal = Schema.is(Rejection);

const isModifier = Schema.is(Modifier);

const isBare = (context: HotkeyRecorderValidationContext) => context.kind === 'chord' && !(context.parsedChord.ctrl || context.parsedChord.alt || context.parsedChord.meta || functionKey.test(context.parsedChord.key ?? ''));

const record = ({ maxSteps = 1, requiresModifier = true, reserved = [], platform = detectPlatform(), registrationId }: Schema.Struct.Type<typeof Options> & { readonly registrationId?: string | undefined }) =>
    Stream.callback<typeof Message.Type>((queue) =>
        Effect.gen(function* () {
            const offer = (message: typeof Message.Type) => {
                Queue.offerUnsafe(queue, message);
            };
            const validate = (keys: Hotkey, context: HotkeyRecorderValidationContext) => {
                const isRejected = reserved.some((other) => areHotkeysEqual(other, keys, platform));
                return (requiresModifier && isBare(context) ? 'unmodified' : undefined) ?? (isRejected ? 'rejected' : true);
            };
            const report = (keys: Hotkey, context: HotkeyRecorderValidationContext) => {
                const conflicts = findHotkeyConflicts(keys, { platform, scope: 'all', excludeIds: Array.fromNullishOr(registrationId), events: context.kind === 'chord' ? [context.event] : context.events });
                offer(Message.Recorded({ keys, conflictingActions: Array.dedupe(conflicts.flatMap(({ registration }) => Array.fromNullishOr(registration.options.meta?.name))), isBrowserShortcut: ReservedKeys.has(keys, { platform }) }));
            };
            const recorder = yield* Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new HotkeyRecorder({ maxSteps, platform, ignoreInputs: false, validate, onRecord: report, onReject: ({ message }) => offer(Message.Rejected({ rejection: isRefusal(message) ? message : 'unreadable' })), onCancel: () => offer(Message.StoppedRecording()), onClear: () => offer(Message.Cleared()) }),
                ),
                (instance) => Effect.sync(() => instance.destroy()),
            );
            const subscriptions = [recorder.store.subscribe(({ steps }) => offer(Message.ChangedSteps({ steps }))), getKeyStateTracker().store.subscribe(({ heldKeys }) => offer(Message.ChangedModifiers({ modifiers: heldKeys.filter(isModifier) })))];
            yield* Effect.addFinalizer(() =>
                Effect.sync(() =>
                    subscriptions.forEach((subscription) => {
                        subscription.unsubscribe();
                    }),
                ),
            );
            recorder.start();
        }),
    );

const idle = { modifiers: [], steps: [], rejection: null } as const;

const Recorder = decorate(
    Html.component({
        name: 'InputShortcut',
        props: Schema.Struct({ ...Options, registrationId: Schema.optional(Schema.String), disabled: Schema.Boolean }),
        model: Schema.Struct({ isRecording: Schema.Boolean, modifiers: Schema.Array(Modifier), steps: Schema.Array(Schema.String), rejection: Schema.NullOr(Rejection), conflictingActions: Schema.Array(Schema.String), isBrowserShortcut: Schema.Boolean }),
        message: Message,
        events: Events,
        restore: false,
    }).make({
        init: () => ({ ...idle, isRecording: false, conflictingActions: [], isBrowserShortcut: false }),
        onPropsChange: ({ disabled }, previous) => (disabled && !previous.disabled ? Message.StoppedRecording() : undefined),
        update: {
            ToggledRecording: ($) => $.evolve({ ...idle, isRecording: !$.model.isRecording }).run(Command.asNoop(HtmlCommand.Focus.make({ ref: Control }))),
            StoppedRecording: ($) => $.evolve({ ...idle, isRecording: false }),
            Cleared: ($) => $.set({ ...idle, isRecording: false, conflictingActions: [], isBrowserShortcut: false }).emit(Events.Cleared()),
            ChangedModifiers: ($, { modifiers }) => $.evolve({ modifiers }),
            ChangedSteps: ($, { steps }) => $.evolve({ steps, rejection: Array.match(steps, { onEmpty: () => $.model.rejection, onNonEmpty: () => null }) }),
            Rejected: ($, { rejection }) => $.evolve({ rejection }),
            Recorded: ($, { keys, conflictingActions, isBrowserShortcut }) => $.set({ ...idle, isRecording: false, conflictingActions, isBrowserShortcut }).emit(Events.Recorded({ keys })),
        },
        subscriptions: ({ model, props }) => [model.isRecording && Subscription.make('record', [Formatter.formatJson(Struct.omit(props, ['disabled']))], () => record(props))],
        parts: (p, model) => ({
            ...model,
            control: p.part('button', (b) =>
                b
                    .ref(Control)
                    .attrs({ type: 'button', 'data-recording': model.isRecording ? '' : undefined })
                    .on('click', Message.ToggledRecording())
                    .on('blur', () => (model.isRecording ? Message.StoppedRecording() : undefined)),
            ),
            clear: p.part('button', (b) => b.attr('type', 'button').on('click', Message.Cleared())),
        }),
    }),
);

const drawShortcut = <Msg, R = never>(h: Localized<Msg>, options: InputShortcut<Msg, R>) => {
    const { key, label, value, onUpdate, onCommit = onUpdate, onClear, disabled = false, busy = false, assignments = {}, platform = detectPlatform(), trailing, errors = [], warnings = [] } = options;
    const labels = texts(h.reads.locale);
    const isLocked = disabled !== false || busy;
    const conflictingActions = value === null ? [] : Record.keys(Record.filter(assignments, (keys) => areHotkeysEqual(keys, value, platform)));
    return Recorder(h, {
        ...(key !== undefined && { key }),
        props: { ...Struct.pick(options, ['maxSteps', 'requiresModifier', 'reserved', 'platform', 'registrationId']), disabled: isLocked },
        onEmit: { Recorded: ({ keys }) => onCommit?.(keys), Cleared: () => onClear },
        view: (recorder) => {
            const { isRecording, rejection, steps, modifiers, isBrowserShortcut } = recorder;
            const rejectionText = Option.map(Option.fromNullOr(rejection), (reason) => labels[reason === 'unmodified' ? platform : reason]);
            const conflictTexts = value === null ? [] : [...Array.dedupe([...conflictingActions, ...recorder.conflictingActions]).map(labels.conflict), ...(isBrowserShortcut ? [labels.browser] : [])];
            const pressedText = [...steps.map((step) => formatForDisplay({ key: step }, { platform })), ...modifiers.map((modifier) => formatForDisplay(modifier, { platform }))].join(' ');
            const valueText = value === null ? '' : formatForDisplay(value, { platform });
            const keysText = isRecording ? pressedText : valueText;
            const prompt = isRecording ? labels.press : labels.record;
            const spokenText = isRecording || value === null ? pressedText : formatForDisplay(value, { platform, useSymbols: false });
            const clearButton = isRecording || value === null || onClear === undefined || isLocked ? undefined : decorate(recorder.clear(h.button), 'button', { size: 'xs', variant: 'ghost', shape: 'square' }).attr('aria-label', labels.clear).children(Icon(h, X));
            return InputField<Msg, R>(h, { ...options, key: undefined, labelElement: 'legend', hasFrame: true, filled: value !== null, errors: [...errors, ...Option.toArray(rejectionText)], warnings: [...warnings, ...conflictTexts], trailing: View.children([trailing, clearButton]) }, (field) =>
                recorder
                    .control(field.control(h.button))
                    .attr('aria-label', `${label}, ${spokenText === '' ? prompt : spokenText}`)
                    .children(keysText === '' ? h.span.attr('part', 'InputShortcut-placeholder').children(prompt) : h.kbd.attrs({ 'aria-hidden': 'true', dir: 'ltr' }).children(keysText)),
            );
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const InputShortcut = Object.assign(drawShortcut, { Value: Keys });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputShortcut };
