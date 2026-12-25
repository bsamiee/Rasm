import { Effect, Schema, SchemaTransformation, Struct } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { Action } from '#/action';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { InstanceEvent } from '#/application/instance-event';
import { Capture } from '#/capture';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { InterfaceQuery } from '#/interface/query';
import { InterfaceSnapshot } from '#/interface/snapshot';
import { InterfaceTree } from '#/interface/tree';
import { omitDefault } from '#/omit-default';

// --- [TYPES] ---------------------------------------------------------------------------

const { instance } = Instance.fields;
const Milliseconds = Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis));
const released = Schema.optionalKey(AutomationError.Json);
const Milliseconds = Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis));
const LaunchEvent = Schema.TaggedUnion({ launched: { instance, identifier: Schema.String, created: Schema.Boolean, replacedOnDisk: Schema.Boolean }, state: { state: Instance.State }, opened: { reply: Schema.Json }, failed: { failure: AutomationError.Json } });
const LoginSession = Schema.Struct({ onConsole: omitDefault(Schema.Boolean, true), ...Struct.Record(['locked', 'asleep', 'secureInput'], omitDefault(Schema.Boolean, false)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const request = <const Tag extends string, const Payload extends Schema.Struct.Fields, Success extends Schema.Top>(tag: Tag, payload: Payload, success: Success) => Rpc.make(tag, { payload, success, error: AutomationError.Thrown });

const Diagnostics = request(
    'diagnostics',
    {
        application: Schema.optionalKey(Schema.Struct({ url: Schema.URL, instance: Schema.optionalKey(instance) })),
        folders: Schema.Array(Schema.Struct({ url: Schema.URL, glob: Schema.optionalKey(Schema.String) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
        since: Schema.optionalKey(Milliseconds),
        limit: Schema.Int.check(Schema.isGreaterThan(0)),
        find: Schema.optionalKey(Schema.String),
    },
    Schema.Struct({ reports: Schema.Array(Instance.CrashReport), samples: Schema.Array(Schema.URL), logs: Schema.Array(Schema.Struct({ file: Schema.String, text: Schema.String })), unified: Action.LogEntry.pipe(Schema.Array, AutomationError.Result), unreadable: Schema.Array(AutomationError.Json) }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

class AutomationRpcs extends RpcGroup.make(
    Rpc.make('subscribe', { success: Schema.Json, stream: true }),
    request('installations', { name: Schema.String }, Installation.Listing),
    request('installation', { url: Schema.URL }, Installation),
    request('installationsOpening', { document: Schema.URL }, Installation.Listing),
    request('dictionary', { url: Schema.URL }, Installation.ScriptingDictionary),
    request('pasteboard', { content: Schema.Boolean }, Action.Pasteboard),
    request('watch', { instance, mode: Instance.ObservationMode }, Instance.Watched),
    request('release', { instance }, Schema.Void),
    request('activate', { instance }, Instance.ActivationState),
    request('quit', { instance, mode: Instance.QuitMode.pipe(Schema.withConstructorDefault(Effect.succeed('asking'))), within: Schema.optionalKey(Milliseconds) }, Schema.Struct({ state: Instance.State, released })),
    request('interface', { instance, scope: InterfaceTree.Scope, known: Schema.optionalKey(Schema.Struct({ build: Schema.OptionFromOptionalKey(Schema.String), containers: Schema.Array(InterfaceElement.Locator), labels: Schema.Array(Schema.String) })) }, InterfaceTree),
    request('query', { instance, query: InterfaceQuery }, InterfaceQuery.Results),
    request('actions', { instance, ref: InterfaceQuery.ElementReference }, Schema.Array(InterfaceQuery.ElementAction)),
    request('intern', { instance, locators: Schema.Array(InterfaceElement.Locator) }, Schema.Array(InterfaceElement.Ref)),
    request('act', Action.fields, Action.Outcome),
    request('execute', { instance, arguments: Schema.Record(Schema.String, Schema.Json).pipe(Schema.withConstructorDefault(Effect.succeed({}))) }, Schema.Struct({ reply: Schema.Json, written: Action.WrittenFiles, released })),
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
            openParameters: Schema.Record(Schema.String, Schema.Json).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
        },
        success: LaunchEvent,
        error: AutomationError.Thrown,
        stream: true,
    }),
) {
    static readonly Diagnostics = Diagnostics;
    static readonly LaunchEvent = LaunchEvent;
    static readonly LoginSession = LoginSession;
    static readonly Event = Schema.TaggedUnion({
        installations: Installation.Listing.fields,
        instances: { read: Instance.pipe(Schema.Array, AutomationError.Result) },
        changed: { read: AutomationError.Result(InstanceEvent) },
        observed: { instance, identifier: Schema.optionalKey(Schema.String), language: Schema.String, user: InterfaceSnapshot.User, observation: InterfaceSnapshot },
        session: { read: AutomationError.Result(LoginSession) },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationRpcs };
