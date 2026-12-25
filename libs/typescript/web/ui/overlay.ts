import { Array, Context, Deferred, Effect, Number, Option, Predicate, Schema, type Semaphore } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Component, Mount, UiAtom, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import type { DrawerDismissReason, PopoverDismissReason } from 'effect/ui/kit';
import { UiError } from '#/errors';
import { LocaleProvider, type Localized } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Opened: {}, Requested: { effect: Schema.Any } });

type Drawing = View.Input<typeof Message.Type, AtomRegistry.AtomRegistry>;

interface Entry {
    readonly id: number;
    readonly open: boolean;
    readonly mounted: Deferred.Deferred<void>;
    readonly draw: (h: Localized<typeof Message.Type>, open: boolean) => Drawing;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const HostName = Context.Reference<string>('@rasm/web-ui/overlay/HostName', { defaultValue: () => 'page' });

const entriesByHost = Atom.family((_hostName: string) => Atom.make<readonly Entry[]>([]).pipe(Atom.keepAlive));

const Entries = UiAtom.family(entriesByHost, { name: 'Overlay' });

const RunEffect = Command.make('OverlayEffect', { args: { effect: Schema.Any } }, ({ effect }: { readonly effect: Effect.Effect<void> }) => effect);

const SignalMount = Mount.make('OverlayMount', { args: { mounted: Schema.Any } }, (_node: HTMLElement, { mounted }: Pick<Entry, 'mounted'>) => Effect.as(Deferred.succeed(mounted, undefined), Component.noop));

const OverlayEntry = Html.component({ name: 'OverlayEntry', props: Schema.Struct({ entry: Schema.declare((value: unknown): value is Entry => Predicate.hasProperty(value, 'mounted')) }), model: Schema.Null, message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: { Opened: ($) => $.model, Requested: ($, args) => $.run(Command.asNoop(RunEffect.make(args))) },
    view: (h) => {
        const { draw, mounted, open } = h.props.entry;
        return h.div.onMount(SignalMount({ mounted })).children(draw(h, open));
    },
});

const OverlayHost = Html.component({ name: 'Overlay', props: Schema.Struct({ hostName: Schema.optional(Schema.String) }), model: Schema.Null, message: Schema.Never, reads: { entries: { provider: Entries, select: (_model: null, { hostName = 'page' }: { readonly hostName?: string | undefined }) => hostName } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.div.attr('part', 'Overlay').children(h.reads.entries.map((entry) => OverlayEntry(h, { key: `${entry.id}`, props: { entry } }))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const awaitFrame =
    'requestAnimationFrame' in globalThis
        ? Effect.callback<void>((resume) => {
              const request = requestAnimationFrame(() => {
                  resume(Effect.void);
              });
              return Effect.sync(() => {
                  cancelAnimationFrame(request);
              });
          })
        : Effect.void;

const open = <Answer>(
    draw: (
        h: Localized<typeof Message.Type>,
        overlay: {
            readonly open: boolean;
            readonly complete: (value: Answer) => Effect.Effect<void>;
            readonly answer: (value: Answer) => typeof Message.Type;
            readonly onOpen: (open: boolean, reason: DrawerDismissReason | PopoverDismissReason) => typeof Message.Type;
            readonly onSettled: (open: boolean) => typeof Message.Type;
        },
    ) => Drawing,
    { dismiss = () => Effect.fail(UiError.of({ _tag: 'Rejected' }, 'overlay')), semaphore }: { readonly dismiss?: ((reason: DrawerDismissReason | PopoverDismissReason) => Effect.Effect<Option.Option<Answer>, UiError>) | undefined; readonly semaphore?: Semaphore.Semaphore | undefined } = {},
): Effect.Effect<Answer, UiError, AtomRegistry.AtomRegistry> => {
    const present = Effect.gen(function* () {
        const registry = yield* AtomRegistry.AtomRegistry;
        const entries = entriesByHost(yield* HostName);
        const result = yield* Deferred.make<Answer, UiError>();
        const mounted = yield* Deferred.make<void>();
        const updateEntries = (update: (current: readonly Entry[]) => readonly Entry[]) =>
            Effect.sync(() => {
                registry.update(entries, update);
            });
        const id = Number.increment(Array.reduce(registry.get(entries), 0, (highest, entry) => Number.max(highest, entry.id)));
        const remove = updateEntries(Array.filter((entry) => entry.id !== id));
        const close = updateEntries(Array.map((entry) => (entry.id === id ? { ...entry, open: false } : entry)));
        const complete = (value: Answer) => Effect.asVoid(Deferred.succeed(result, value));
        const requestDismissal = (reason: DrawerDismissReason | PopoverDismissReason) => Effect.matchEffect(dismiss(reason), { onFailure: (error) => Effect.asVoid(Deferred.fail(result, error)), onSuccess: Option.match({ onNone: () => Effect.void, onSome: complete }) });
        const entry: Entry = {
            id,
            open: true,
            mounted,
            draw: (h, isOpen) =>
                draw(h, {
                    open: isOpen,
                    complete,
                    answer: (value) => Message.Requested({ effect: complete(value) }),
                    onOpen: (isOpening, reason) => (isOpening ? Message.Opened() : Message.Requested({ effect: requestDismissal(reason) })),
                    onSettled: (hasOpened) => (hasOpened ? Message.Opened() : Message.Requested({ effect: remove })),
                }),
        };
        yield* Effect.acquireRelease(updateEntries(Array.append(entry)), () => Effect.flatMap(Deferred.isDone(mounted), (isMounted) => (isMounted ? close : remove)));
        yield* Effect.raceFirst(Deferred.await(mounted), Effect.repeat(awaitFrame, { times: 1 }).pipe(Effect.andThen(Effect.fail(UiError.of({ _tag: 'Unhosted' }, 'overlay')))));
        return yield* Deferred.await(result);
    }).pipe(Effect.scoped);
    return semaphore === undefined ? present : semaphore.withPermit(present);
};

const Overlay = Object.assign(OverlayHost, { open, HostName });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
