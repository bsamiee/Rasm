import { translate } from '@rasm/intl/translate';
import { ShortcutRecording } from '@rasm/web-interaction/keyboard/recording';
import { ReservedKeys } from '@rasm/web-interaction/keyboard/reserved';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { type AppHotkeyBinding, detectPlatform, type Hotkey } from '@tanstack/hotkeys';
import { Array, Option, Record, Schema, Struct } from 'effect';
import { Command, UiSchema, View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { X } from 'lucide';
import { Icon } from '#/display/icon';
import { DisplayShortcut } from '#/display/shortcut';
import { InputField } from '#/input/field';
import type { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const Control = Html.ref('InputShortcutControl', 'button');

const idle = { modifiers: [], steps: [], rejection: null } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const { Options, Fields } = ShortcutRecording;

interface InputShortcut<Msg, R = never> extends InputField<Hotkey, Msg, R>, Schema.Struct.Type<typeof Options> {
    readonly assignments?: Record.ReadonlyRecord<string, AppHotkeyBinding> | undefined;
}

const Events = UiSchema.TaggedEnum({ Recorded: { keys: ShortcutRecording.Value }, Cleared: {} });
const Message = UiSchema.TaggedEnum({ ToggledRecording: {}, ...Fields });

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const Recorder = Part(
    Html.component({
        name: 'InputShortcut',
        props: Schema.Struct({ ...Options, disabled: Schema.Boolean }),
        model: Schema.Struct({ isRecording: Schema.Boolean, ...Fields.ChangedModifiers, ...Fields.ChangedSteps, rejection: Schema.NullOr(Fields.Rejected.rejection), recording: Schema.NullOr(Schema.Struct(Fields.Recorded)) }),
        message: Message,
        events: Events,
        restore: false,
    }).make({
        init: () => ({ ...idle, isRecording: false, recording: null }),
        onPropsChange: ({ disabled }, previous) => (disabled && !previous.disabled ? Message.StoppedRecording() : undefined),
        update: {
            ToggledRecording: ($) => $.evolve({ ...idle, isRecording: !$.model.isRecording }).run(Command.asNoop(HtmlCommand.Focus.make({ ref: Control }))),
            StoppedRecording: ($) => $.evolve({ ...idle, isRecording: false }),
            Cleared: ($) => $.set({ ...idle, isRecording: false, recording: null }).emit(Events.Cleared()),
            ChangedModifiers: ($, { modifiers }) => $.evolve({ modifiers }),
            ChangedSteps: ($, { steps }) => $.evolve({ steps, rejection: Array.match(steps, { onEmpty: () => $.model.rejection, onNonEmpty: () => null }) }),
            Rejected: ($, { rejection }) => $.evolve({ rejection }),
            Recorded: ($, { keys, conflictingActions, isBrowserShortcut }) => $.set({ ...idle, isRecording: false, recording: { keys, conflictingActions, isBrowserShortcut } }).emit(Events.Recorded({ keys })),
        },
        subscriptions: ({ model, props }) => [model.isRecording && ShortcutRecording(Struct.omit(props, ['disabled']))],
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

const InputShortcut = <Msg, R = never>(h: Localized<Msg>, options: InputShortcut<Msg, R>) => {
    const { key, label, value, onUpdate, onCommit = onUpdate, onClear, disabled = false, busy = false, assignments = {}, platform = detectPlatform(), trailing, errors = [], warnings = [] } = options;
    const labels = texts(h.reads.locale);
    const isLocked = disabled !== false || busy;
    const conflictingActions = value === null ? [] : Record.keys(Record.filter(assignments, (keys) => Shortcuts.overlaps(keys, value, platform)));
    return Recorder(h, {
        ...(key !== undefined && { key }),
        props: { ...Struct.pick(options, Struct.keys(Options)), disabled: isLocked },
        onEmit: { Recorded: ({ keys }) => onCommit?.(keys), Cleared: () => onClear },
        view: (recorder) => {
            const { isRecording, rejection, steps, modifiers, recording } = recorder;
            const rejectionText = Option.map(Option.fromNullOr(rejection), (reason) => labels[reason === 'unmodified' ? platform : reason]);
            const current = recording !== null && Shortcuts.overlaps(value, recording.keys, platform) ? recording : undefined;
            const isBrowserShortcut = current?.isBrowserShortcut ?? (value !== null && ReservedKeys.has(value, { platform }));
            const conflictTexts = [...Array.dedupe([...conflictingActions, ...(current?.conflictingActions ?? [])]).map(labels.conflict), ...(isBrowserShortcut ? [labels.browser] : [])];
            const { visible, spoken } = DisplayShortcut.labels({ keys: isRecording ? [...steps, ...modifiers] : (value ?? []), platform });
            const prompt = isRecording ? labels.press : labels.record;
            const clearButton = isRecording || value === null || onClear === undefined || isLocked ? undefined : Part(recorder.clear(h.button), 'button', { size: 'xs', variant: 'ghost', shape: 'square' }).attr('aria-label', labels.clear).children(Icon(h, X));
            return InputField<Msg, R>(h, { ...options, key: undefined, labelElement: 'legend', hasFrame: true, filled: value !== null, errors: [...errors, ...Option.toArray(rejectionText)], warnings: [...warnings, ...conflictTexts], trailing: View.children([trailing, clearButton]) }, (field) =>
                recorder
                    .control(field.control(h.button))
                    .attr('aria-label', Array.dedupe(visible === '' ? [label, prompt] : [label, visible, spoken]).join(', '))
                    .children(visible === '' ? h.span.class('part-InputShortcut-placeholder').children(prompt) : h.kbd.attrs({ 'aria-hidden': 'true', dir: 'ltr' }).children(visible)),
            );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputShortcut };
