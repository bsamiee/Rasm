import { Effect, Schema, SchemaTransformation, Struct } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { Action } from '#/action';
import { AppleEventValue } from '#/application/apple-event';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { InstanceEvent } from '#/application/instance-event';
import { Capture } from '#/capture';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { InterfaceQuery } from '#/interface/query';
import { Shortcut } from '#/interface/shortcut';
import { InterfaceSnapshot } from '#/interface/snapshot';
import { InterfaceTree } from '#/interface/tree';

// --- [TYPES] ---------------------------------------------------------------------------

const { instance } = Instance.fields;
const openParameters = AppleEventValue.Arguments.pipe(Schema.withConstructorDefault(Effect.succeed({})));
const released = Schema.optionalKey(AutomationError.Json);
const within = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis), Schema.optionalKey);
const LaunchPresentation = Schema.Struct(Struct.Record(['hides', 'hidesOthers', 'isForPrinting', 'promptsUserIfNeeded', 'addsToRecentItems', 'requiresUniversalLinks', 'restoresState'], Schema.optionalKey(Schema.Boolean)));

const LaunchEvent = Schema.TaggedUnion({
    launched: { instance, identifier: Schema.String, created: Schema.Boolean, replacedOnDisk: Schema.Boolean },
    state: { state: Instance.State },
    activated: { activation: AutomationError.Result(Instance.ActivationState) },
    opened: { reply: AppleEventValue },
    failed: { failure: AutomationError.Json },
});

const LoginSession = Schema.Struct({ ...Struct.Record(['onConsole', 'asleep'], Schema.Boolean), locked: Schema.optionalKey(Schema.Boolean), secureInput: Schema.optionalKey(Schema.Struct({ frontmostWhenEnabled: Schema.optionalKey(Schema.Int) })) });
const StepOutcome = Action.StepOutcome.mapFields(({ tried, popUps, disturbed, ...fields }) => ({ ...fields, tried: tried.schema.to, popUps: popUps.schema.to, disturbed: disturbed.schema.to }));

const Observation = InterfaceSnapshot.mapFields(({ modal, truncated, controls, ...fields }) => ({
    ...fields,
    modal: modal.schema.to,
    truncated: truncated.schema.to,
    controls: Schema.Record(
        controls.key,
        controls.value.mapFields(({ positional, ...control }) => ({ ...control, positional: positional.schema.to, shortcut: Schema.OptionFromOptionalKey(Shortcut.mapFields(({ key, modifiers }) => ({ key, modifiers: modifiers.schema.to }))) })),
    ),
}));

// --- [OPERATIONS] ----------------------------------------------------------------------

const request = <const Tag extends string, const Payload extends Schema.Struct.Fields, Success extends Schema.Top>(tag: Tag, payload: Payload, success: Success) => Rpc.make(tag, { payload, success, error: AutomationError.Thrown });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Diagnostics = request(
    'diagnostics',
    {
        application: Schema.optionalKey(Schema.Struct({ url: Schema.URL, instance: Schema.optionalKey(instance) })),
        folders: Schema.Array(Schema.Struct({ url: Schema.URL, glob: Schema.optionalKey(Schema.String) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
        since: within,
        limit: Schema.Int.check(Schema.isGreaterThan(0)),
        find: Schema.optionalKey(Schema.String),
    },
    Schema.Struct({ reports: Schema.Array(Instance.CrashReport), samples: Schema.Array(Schema.URL), logs: Schema.Array(Schema.Struct({ file: Schema.String, text: Schema.String })), unified: Action.LogEntry.pipe(Schema.Array, AutomationError.Result), unreadable: Schema.Array(AutomationError.Json) }),
);

class AutomationRpcs extends RpcGroup.make(
    Rpc.make('subscribe', { success: Schema.Json, error: AutomationError.Thrown, stream: true }),
    request('installations', { name: Schema.String }, Installation.Listing),
    request('installation', { url: Schema.URL }, Installation),
    request('installationsOpening', { document: Schema.URL }, Schema.Struct({ ...Installation.Listing.fields, default: Schema.optionalKey(Schema.URL) })),
    request('dictionary', { url: Schema.URL, instance: Schema.optionalKey(instance), prompting: Schema.optionalKey(Schema.Boolean), within }, Installation.ScriptingDictionary),
    request('pasteboard', { content: Schema.Boolean }, Action.Pasteboard),
    request('watch', { instance, mode: Instance.ObservationMode }, Instance.Watched),
    request('release', { instance }, Schema.Void),
    request('activate', { instance }, Instance.ActivationState),
    request('quit', { instance, mode: Instance.QuitMode.pipe(Schema.withConstructorDefault(Effect.succeed('asking'))), within }, Schema.Struct({ state: Instance.State, released })),
    request('interface', { instance, scope: InterfaceTree.Scope, known: Schema.optionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), containers: Schema.Array(InterfaceElement.Locator), labels: Schema.Array(Schema.String) })) }, InterfaceTree),
    request('query', { instance, query: InterfaceQuery }, InterfaceQuery.Results),
    request('intern', { instance, locators: Schema.Array(InterfaceElement.Locator) }, Schema.Array(InterfaceElement.Ref)),
    request(
        'act',
        Action.fields,
        Action.Outcome.mapFields((fields) => ({ ...fields, outcomes: Schema.Array(AutomationError.Result(StepOutcome)) })),
    ),
    request('execute', { instance, command: Schema.optionalKey(AppleEventValue.EventCode), arguments: openParameters, within }, Schema.Struct({ reply: AppleEventValue, written: Action.WrittenFiles, released })),
    request('capture', { instance, ...Capture.fields }, Capture.Outcome),
    request('screen', Struct.pick(Capture.fields, ['longestSide']), Capture.Outcome),
    request('scale', { image: Schema.Uint8Array, longestSide: Capture.LongestSide }, Schema.Struct(Struct.pick(Capture.Image.fields, ['png', 'width', 'height']))),
    Diagnostics,
    Rpc.make('launch', {
        payload: {
            url: Schema.URL,
            documents: Schema.Array(Schema.URL).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
            arguments: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
            environment: Schema.Record(Schema.String, Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
            new: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
            openParameters,
            instance: Schema.optionalKey(instance),
            activate: Schema.optionalKey(Schema.Boolean),
            presentation: Schema.optionalKey(LaunchPresentation),
            within,
        },
        success: LaunchEvent,
        error: AutomationError.Thrown,
        stream: true,
    }),
) {
    static readonly Timeout = within.schema;
    static readonly Diagnostics = Diagnostics;
    static readonly LaunchEvent = LaunchEvent;
    static readonly LaunchPresentation = LaunchPresentation;
    static readonly LoginSession = LoginSession;

    static readonly Event = Schema.TaggedUnion({
        installations: Installation.Listing.fields,
        instances: { read: Instance.pipe(Schema.Array, AutomationError.Result) },
        changed: { referenceScope: Instance.fields.referenceScope.schema, read: AutomationError.Result(InstanceEvent) },
        observed: { instance, identifier: Schema.optionalKey(Schema.String), language: Schema.String, user: InterfaceSnapshot.User, observation: Observation },
        session: { read: AutomationError.Result(LoginSession) },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationRpcs };
