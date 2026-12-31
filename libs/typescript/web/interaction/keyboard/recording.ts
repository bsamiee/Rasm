import { detectPlatform, findHotkeyConflicts, getKeyStateTracker, HOTKEY_PLATFORMS, type Hotkey, type HotkeyChord, HotkeyRecorder, type HotkeyRecorderValidationContext, loadKeyboardLayout, MODIFIER_ORDER, validateHotkey } from '@tanstack/hotkeys';
import { Array, Formatter, Predicate, Schema } from 'effect';
import { Subscription, UiSchema } from 'effect/ui';
import { ReservedKeys } from '#/keyboard/reserved';

// --- [TYPES] ---------------------------------------------------------------------------

const Value = Schema.declare((value): value is Hotkey => (Predicate.isString(value) || (Array.isArray(value) && value.every(Predicate.isString))) && validateHotkey(value).valid, { expected: 'Hotkey' });

const Options = {
    platform: Schema.optional(Schema.Literals(HOTKEY_PLATFORMS)),
    registrationId: Schema.optional(Schema.String),
    requiresModifier: Schema.optional(Schema.Boolean),
    reserved: Schema.optional(Schema.Array(Value)),
    maxSteps: Schema.optional(Schema.Int.check(Schema.isGreaterThan(0))),
    recordBy: Schema.optionalKey(Schema.Literals(['auto', 'code', 'key'])),
    recordTab: Schema.optionalKey(Schema.Boolean),
    commitKeys: Schema.optionalKey(Schema.Literals(['enter', 'none'])),
    idleTimeoutMs: Schema.optionalKey(Schema.Finite),
};

const Modifier = Schema.Literals(MODIFIER_ORDER);

const Fields = {
    StoppedRecording: {},
    Cleared: {},
    ChangedModifiers: { modifiers: Schema.Array(Modifier) },
    ChangedSteps: { steps: Schema.Array(Schema.declare((step): step is HotkeyChord => Predicate.isString(step) && validateHotkey(step).valid)) },
    Rejected: { rejection: Schema.Literals(['unmodified', 'rejected', 'unreadable']) },
    Recorded: { keys: Value, conflictingActions: Schema.Array(Schema.String), isBrowserShortcut: Schema.Boolean },
};

const Message = UiSchema.TaggedEnum(Fields);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRefusal = Schema.is(Fields.Rejected.rejection);

const isModifier = Schema.is(Modifier);

const isBare = (context: HotkeyRecorderValidationContext) => context.kind === 'chord' && !(context.parsedChord.ctrl || context.parsedChord.alt || context.parsedChord.meta || /^F\d{1,2}$/v.test(context.parsedChord.code ?? context.parsedChord.key));

const presses = (context: HotkeyRecorderValidationContext) => (context.kind === 'chord' ? [context.event] : context.events);

const record = (options: Schema.Struct.Type<typeof Options>) => {
    const { maxSteps = 1, requiresModifier = true, reserved = [], platform = detectPlatform(), registrationId, ...capture } = options;
    return Subscription.direct<null, typeof Message.Type>('Shortcuts.record', [Formatter.formatJson(options)], null, (_context, { emit }) => {
        const validate = (keys: Hotkey, context: HotkeyRecorderValidationContext) => {
            const events = presses(context);
            const isUnmodified = requiresModifier && isBare(context);
            const refusal = isUnmodified ? 'unmodified' : 'rejected';
            return isUnmodified || reserved.some((other) => ReservedKeys.matches(other, keys, platform, events)) ? refusal : true;
        };
        const onRecord = (keys: Hotkey, context: HotkeyRecorderValidationContext) => {
            const events = presses(context);
            const conflicts = findHotkeyConflicts(keys, { platform, scope: 'all', excludeIds: Array.fromNullishOr(registrationId), events });
            const conflictingActions = Array.dedupe(conflicts.flatMap(({ registration }) => Array.fromNullishOr(registration.options.meta?.name)));
            emit(Message.Recorded({ keys, conflictingActions, isBrowserShortcut: ReservedKeys.has(keys, { platform }, events) }));
        };
        const recorder = new HotkeyRecorder({
            ...capture,
            maxSteps,
            platform,
            ignoreInputs: false,
            validate,
            onRecord,
            onReject: ({ message }) => emit(Message.Rejected({ rejection: isRefusal(message) ? message : 'unreadable' })),
            onCancel: () => emit(Message.StoppedRecording()),
            onClear: () => emit(Message.Cleared()),
        });
        const releaseLayout = loadKeyboardLayout();
        const { store } = getKeyStateTracker();
        const modifiers = store.subscribe(({ heldKeys }) => emit(Message.ChangedModifiers({ modifiers: heldKeys.filter(isModifier) })));
        const steps = recorder.store.subscribe((state) => emit(Message.ChangedSteps({ steps: state.steps })));
        recorder.start();
        return () => {
            modifiers.unsubscribe();
            steps.unsubscribe();
            recorder.destroy();
            releaseLayout();
        };
    });
};

const ShortcutRecording = Object.assign(record, { Value, Options, Fields, Message });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShortcutRecording };
