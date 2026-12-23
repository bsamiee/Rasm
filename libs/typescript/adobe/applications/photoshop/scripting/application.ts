import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { UxpHost } from '@rasm/uxp/host';
import { action, app, constants, core } from 'adobe:photoshop';
import { Array, Context, Deferred, Effect, Exit, Option, Record, Schema, Struct } from 'effect';
import type { ColorSampler } from 'photoshop/dom/ColorSampler';
import type { ActionDescriptor, ExecutionContext } from 'photoshop/dom/CoreModules';
import type { Document } from 'photoshop/dom/Document';

// --- [TYPES] ---------------------------------------------------------------------------

const Identified = Schema.Struct({ id: Schema.Int });
const Hosted = Schema.Struct({ hostName: Schema.NonEmptyString });
const ActiveTool = Schema.Struct({ key: Schema.String, title: Schema.String, classId: Schema.String });

class Photoshop extends Context.Service<Photoshop>()('@rasm/photoshop/scripting/application/Photoshop', {
    make: Effect.sync(() => {
        const channel = Containment.kind({ items: (document: Document) => document.channels, key: { fields: { name: Schema.String } }, by: { name: (document, name) => document.channels.getByName(String(name)) }, owner: Struct.get('parent') });
        return {
            containment: new Containment(app, {
                document: Containment.kind({ items: (photoshop: typeof app) => photoshop.documents, key: Identified }),
                textFont: Containment.kind({ items: (photoshop: typeof app) => photoshop.fonts, key: { fields: { postScriptName: Schema.String } }, by: { postScriptName: (photoshop, name) => photoshop.fonts.getByName(String(name)) } }),
                layer: Containment.kind({ items: (owner: Document | Document['layers'][number]) => owner.layers, key: Identified, nested: true, owner: ({ document }) => document }),
                artboard: Containment.kind({ items: (document: Document) => document.artboards, key: Identified }),
                componentChannel: channel,
                alphaChannel: channel,
                colorSampler: Containment.kind({ items: (document: Document) => document.colorSamplers, owner: Struct.get<ColorSampler, 'parent'>('parent') }),
                countItem: Containment.kind({ items: (document: Document) => document.countItems, owner: ({ parent }) => parent.parent }),
                guide: Containment.kind({ items: (document: Document) => document.guides, key: Identified, owner: Struct.get('parent') }),
                historyState: Containment.kind({ items: (document: Document) => document.historyStates, key: Identified, owner: Struct.get('parent') }),
                layerComp: Containment.kind({ items: (document: Document) => document.layerComps, key: Identified, owner: Struct.get('parent') }),
                pathItem: Containment.kind({ items: (document: Document) => document.pathItems, key: Identified, owner: Struct.get('parent') }),
            }),
        };
    }),
}) {
    static readonly play = (commands: ActionDescriptor[]) =>
        Effect.flatMap(Effect.tryPromise({ try: () => action.batchPlay(commands, {}), catch: ObjectModelError.refused(Array.map(commands, Struct.get('_obj')).join(', ')) }), (replies) =>
            Option.match(
                Array.findFirst(Array.zip(commands, replies), ([{ _obj: command }, reply]) => Option.map(decodeRefusal(reply), ObjectModelError.refused(command))),
                { onNone: () => Effect.succeed(replies), onSome: Effect.fail },
            ),
        );
    static readonly property = <const Fields extends Schema.Struct.Fields>(reply: Schema.Struct<Fields>, _ref: 'application' | 'document' = 'application') =>
        Photoshop.play(Array.map(Struct.keys(reply.fields), (_property) => ({ _obj: 'get', _target: [{ _property }, { _ref, _enum: 'ordinal', _value: 'targetEnum' }] }))).pipe(Effect.flatMap((replies) => Schema.decodeUnknownEffect(reply)(Object.assign({}, ...replies))));
    static readonly application = Effect.map(Photoshop.property(Hosted), Struct.get('hostName'));
    static readonly activeTool = Effect.tryPromise({ try: () => core.getActiveTool(), catch: ObjectModelError.refused('active tool') }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(ActiveTool)));
    static readonly #cancelled = (context: ExecutionContext) =>
        Effect.callback<never>((resume) => {
            Object.assign(context, { onCancel: () => resume(Effect.interrupt) });
            return Effect.sync(() => Object.assign(context, { onCancel: undefined }));
        });
    static readonly modal = Effect.fnUntraced(function* <A, E, R>(commandName: string, body: (context: ExecutionContext) => Effect.Effect<A, E, R>) {
        const [services, outcome] = yield* Effect.all([Effect.context<R>(), Deferred.make<A, E | ObjectModelError>()]);
        yield* Effect.tryPromise({
            try: (signal) =>
                core.executeAsModal(
                    (context) =>
                        Effect.runPromiseWith(services)(
                            Effect.raceFirst(
                                Photoshop.#cancelled(context),
                                Effect.suspend(() => body(context)),
                            ).pipe(Deferred.into(outcome)),
                            { signal },
                        ),
                    { commandName },
                ),
            catch: (cause) => Option.match(decodeRejected(cause), { onNone: () => ObjectModelError.refused(commandName)(cause), onSome: (reason) => ObjectModelError.from(reason, commandName)(cause) }),
        }).pipe(Effect.catch((error) => Deferred.fail(outcome, error)));
        return yield* Deferred.await(outcome);
    });
    static readonly history = <A, E, R>(label: string, { hostControl }: ExecutionContext, body: Effect.Effect<A, E, R>) =>
        app.documents.reduce<Effect.Effect<A, E | ObjectModelError, R>>(
            (inner, { id }) =>
                Effect.acquireUseRelease(
                    Effect.tryPromise({ try: () => hostControl.suspendHistory({ documentID: id, name: label }), catch: ObjectModelError.refused(`suspendHistory of document ${id}`) }),
                    () => inner,
                    (suspension, exit) =>
                        Effect.when(
                            Effect.tryPromise({ try: () => hostControl.resumeHistory(suspension, Exit.isSuccess(exit)), catch: ObjectModelError.refused(`resumeHistory of document ${id}`) }),
                            Effect.sync(() => action.validateReference({ _ref: 'document', _id: id })),
                        ),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRejected = Schema.decodeUnknownOption(Schema.Struct({ _tag: Schema.Union(Record.collect({ Cancelled: 2, Unavailable: 9 } as const, (tag, code) => Schema.Literal(code).transform(tag))) }).pipe(Schema.encodeKeys({ _tag: 'number' })));
const decodeRefusal = Schema.decodeUnknownOption(Schema.Struct({ _obj: Schema.Literal('error'), message: Schema.String, result: Schema.Int }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Photoshop };
