import { Containment } from '@rasm/object-model/containment.es5';
import { HostError } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/plugin';
import { action, app, constants, core } from 'adobe:photoshop';
import { Array, Context, Effect, Exit, Layer, Option, Record, Schema, Struct } from 'effect';
import type { ActionDescriptor, ExecutionContext } from 'photoshop/dom/CoreModules';
import type { Document } from 'photoshop/dom/Document';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REJECTIONS = { Cancelled: 2, Unavailable: 9 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Identified = Schema.Struct({ id: Schema.Int });
const Rejected = Schema.Struct({ number: Schema.Union(Record.collect(REJECTIONS, (tag, code) => Schema.Literal(code).transform(tag))) });
const Refusal = Schema.Struct({ _obj: Schema.Literal('error'), message: Schema.String, result: Schema.Int });
const Hosted = Schema.Struct({ hostName: Schema.NonEmptyString });
const ActiveTool = Schema.Struct({ key: Schema.String, title: Schema.String, classId: Schema.String });

// --- [SERVICES] ------------------------------------------------------------------------

class Photoshop extends Context.Service<Photoshop>()('@rasm/photoshop/scripting/application/Photoshop', {
    make: Effect.sync(() => {
        const channel = Containment.kind({ items: (document: Document) => document.channels, key: { fields: { name: Schema.String } }, by: { name: (document, name) => document.channels.getByName(String(name)) }, owner: Containment.parent });
        return {
            containment: {
                root: app,
                kinds: {
                    document: Containment.kind({ items: (photoshop: typeof app) => photoshop.documents, key: Identified }),
                    textFont: Containment.kind({ items: (photoshop: typeof app) => photoshop.fonts, key: { fields: { postScriptName: Schema.String } }, by: { postScriptName: (photoshop, name) => photoshop.fonts.getByName(String(name)) } }),
                    layer: Containment.kind({ items: (owner: Document | Document['layers'][number]) => owner.layers, key: Identified, nested: true, owner: ({ document }) => document }),
                    artboard: Containment.kind({ items: (document: Document) => document.artboards, key: Identified }),
                    componentChannel: channel,
                    alphaChannel: channel,
                    colorSampler: Containment.kind({ items: (document: Document) => document.colorSamplers, owner: Containment.parent }),
                    countItem: Containment.kind({ items: (document: Document) => document.countItems, owner: ({ parent }) => parent.parent }),
                    guide: Containment.kind({ items: (document: Document) => document.guides, key: Identified, owner: Containment.parent }),
                    historyState: Containment.kind({ items: (document: Document) => document.historyStates, key: Identified, owner: Containment.parent }),
                    layerComp: Containment.kind({ items: (document: Document) => document.layerComps, key: Identified, owner: Containment.parent }),
                    pathItem: Containment.kind({ items: (document: Document) => document.pathItems, key: Identified, owner: Containment.parent }),
                },
            } satisfies Containment,
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly play = (commands: ActionDescriptor[]) =>
        Effect.flatMap(Effect.tryPromise({ try: () => action.batchPlay(commands, {}), catch: HostError.refused(Array.map(commands, Struct.get('_obj')).join(', ')) }), (replies) =>
            Option.match(
                Array.findFirst(Array.zip(commands, replies), ([{ _obj: command }, reply]) => Option.map(Schema.decodeUnknownOption(Refusal)(reply), HostError.refused(command))),
                { onNone: () => Effect.succeed(replies), onSome: Effect.fail },
            ),
        );
    static readonly property = <const Fields extends Schema.Struct.Fields>(reply: Schema.Struct<Fields>, _ref: 'application' | 'document' = 'application') =>
        Photoshop.play(Array.map(Struct.keys(reply.fields), (_property) => ({ _obj: 'get', _target: [{ _property }, { _ref, _enum: 'ordinal', _value: 'targetEnum' }] }))).pipe(Effect.flatMap((replies) => Schema.decodeUnknownEffect(reply)(Object.assign({}, ...replies))));
    static readonly application = Effect.map(Photoshop.property(Hosted), Struct.get('hostName'));
    static readonly activeTool = Effect.tryPromise({ try: () => core.getActiveTool(), catch: HostError.refused('active tool') }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(ActiveTool)));
    static readonly #cancelled = (context: ExecutionContext) =>
        Effect.callback<never>((resume) => {
            Object.assign(context, { onCancel: () => resume(Effect.interrupt) });
            return Effect.sync(() => Object.assign(context, { onCancel: undefined }));
        });
    static readonly modal = Effect.fnUntraced(function* <A, E, R>(commandName: string, body: (context: ExecutionContext) => Effect.Effect<A, E, R>) {
        const services = yield* Effect.context<R>();
        const settled = yield* Effect.tryPromise({
            try: (signal): Promise<unknown> => core.executeAsModal((context) => Effect.runPromiseExitWith(services)(Effect.raceFirst(body(context), Photoshop.#cancelled(context)), { signal }), { commandName }),
            catch: (cause) => Option.match(Schema.decodeUnknownOption(Rejected)(cause), { onNone: () => HostError.refused(commandName)(cause), onSome: ({ number: _tag }) => HostError.of({ _tag }, commandName)(cause) }),
        });
        return yield* yield* Effect.orDie(Schema.decodeUnknownEffect(Schema.declare((value: unknown): value is Exit.Exit<A, E> => Exit.isExit(value)))(settled));
    });
    static readonly history = <A, E, R>(label: string, { hostControl }: ExecutionContext, body: Effect.Effect<A, E, R>) =>
        app.documents.reduce<Effect.Effect<A, E | HostError, R>>(
            (inner, { id }) =>
                Effect.acquireUseRelease(
                    Effect.tryPromise({ try: () => hostControl.suspendHistory({ documentID: id, name: label }), catch: HostError.refused(`suspendHistory of document ${id}`) }),
                    () => inner,
                    (suspension, exit) => (action.validateReference({ _ref: 'document', _id: id }) ? Effect.tryPromise({ try: () => hostControl.resumeHistory(suspension, Exit.isSuccess(exit)), catch: HostError.refused(`resumeHistory of document ${id}`) }) : Effect.void),
                ),
            body,
        );
    static readonly suppressDialogs = UxpHost.preserve(app, { displayDialogs: constants.DialogModes.ERROR });
    static readonly execute = (code: string, label: string) =>
        Photoshop.modal(label, (context) =>
            Photoshop.history(
                label,
                context,
                Photoshop.use(({ containment }) => UxpHost.execute(containment, code)),
            ),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Photoshop };
