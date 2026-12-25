import type { Action, Project, premierepro, Sequence, TickTime } from '@adobe/premierepro';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { listen } from '@rasm/object-model/listen';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Array, Cause, Context, Effect, Layer, MutableRef, Option, Path, Predicate, Schema, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Module = Schema.declare((module): module is premierepro => Array.every(['Project', 'Exporter', 'EventManager', 'Constants'] satisfies readonly (keyof premierepro)[], (key) => Predicate.hasProperty(module, key)));
const SequenceKey = Schema.Struct({ guid: Schema.Unknown });

class PremierePro extends Context.Service<PremierePro>()('@rasm/premierepro/application/PremierePro', { make: UxpHost.require('premierepro', Module) }) {
    // --- [OBJECTS]

    static readonly project = PremierePro.use(({ Project: projects }) => Effect.tryPromise({ try: () => projects.getActiveProject(), catch: ObjectModelError.refused('active project') })).pipe(Effect.map((project: Project | null) => Option.fromNullOr(project)));
    static readonly snapshot = Effect.gen(function* () {
        const project = yield* PremierePro.project;
        const sequences = yield* Option.match(project, { onNone: () => Effect.succeed(Array.empty<Sequence>()), onSome: (open) => Effect.tryPromise({ try: () => open.getSequences(), catch: ObjectModelError.refused(`sequences of project ${open.name}`) }) });
        const active = Option.getOrUndefined(project);
        const containment = new Containment({ project: active }, { project: Containment.kind({ property: (root: { readonly project: Project | undefined }) => root.project }), sequence: Containment.kind({ items: () => sequences, key: SequenceKey, owner: () => active }) });
        return { containment, sequences };
    });

    static readonly sequence = Effect.fnUntraced(function* (target: Specifier) {
        const { containment, sequences } = yield* PremierePro.snapshot;
        const found = yield* containment.resolve(target);
        return yield* Effect.fromOption(
            Array.findFirst(sequences, (held) => held === found),
            SearchError.from({ _tag: 'Missing' }, 'sequence', { query: target.path }),
        );
    });

    // --- [EXECUTION]

    static readonly execute = (code: string) => Effect.flatMap(PremierePro.snapshot, ({ containment }) => containment.evaluate(code));
    static readonly commit = Effect.fnUntraced(function* (label: string, plan: (project: Project) => readonly { readonly subject: string; readonly action: Action }[]) {
        const project = yield* Effect.flatMap(
            PremierePro.project,
            Effect.fromOption(() => new Cause.NoSuchElementError(`${label}: no active project`)),
        );
        const refused = ObjectModelError.refused(label);
        const declined = yield* Effect.try({
            try: () => {
                const held = MutableRef.make<readonly string[]>([]);
                project.lockedAccess(() => {
                    const planned = plan(project);
                    project.executeTransaction((compound) => {
                        MutableRef.set(held, planned.filter(({ action }) => !compound.addAction(action)).map(Struct.get('subject')));
                    }, label);
                });
                return MutableRef.get(held);
            },
            catch: refused,
        });
        yield* Array.match(declined, { onEmpty: () => Effect.void, onNonEmpty: (subjects) => refused({ declined: subjects }) });
    });
    static readonly encode = Effect.fnUntraced(function* (
        target: Specifier,
        { nativePath }: Pick<File, 'nativePath'>,
        { preset, area = 'FULL', queued = false }: { readonly preset?: string | undefined; readonly area?: keyof premierepro['Constants']['ExportArea'] | undefined; readonly queued?: boolean | undefined } = {},
    ) {
        const [{ EncoderManager, Constants: constants }, sequence] = yield* Effect.all([PremierePro, PremierePro.sequence(target)]);
        const refused = ObjectModelError.refused(`export of sequence ${sequence.name} to ${nativePath}`);
        yield* Effect.tryPromise({ try: () => EncoderManager.getManager().exportSequenceWithArea(sequence, constants.ExportType[queued ? 'QUEUE_TO_AME' : 'IMMEDIATELY'], { outputFile: nativePath, exportArea: constants.ExportArea[area], ...(preset !== undefined && { presetFile: preset }) }), catch: refused }).pipe(
            Effect.filterOrFail(Predicate.isTruthy, () => refused()),
        );
    });
    static readonly exportTimeline = Effect.fnUntraced(function* (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, format: 'FinalCutProXML' | 'OpenTimelineIO' = 'OpenTimelineIO') {
        const [{ ProjectConverter }, sequence] = yield* Effect.all([PremierePro, PremierePro.sequence(target)]);
        const refused = ObjectModelError.refused(`${format} of sequence ${sequence.name} to ${nativePath}`);
        yield* Effect.tryPromise({ try: () => ProjectConverter[`exportAs${format}`](sequence, nativePath, true), catch: refused }).pipe(Effect.filterOrFail(Predicate.isTruthy, () => refused()));
    });
    static readonly render = Effect.fnUntraced(function* (target: Specifier, { name, nativePath }: Pick<File, 'name' | 'nativePath'>, { time, width, height }: { readonly time?: TickTime | undefined; readonly width?: number | undefined; readonly height?: number | undefined } = {}) {
        const [{ Exporter }, sequence, path] = yield* Effect.all([PremierePro, PremierePro.sequence(target), Path.Path]);
        const refused = ObjectModelError.refused(`exportSequenceFrame of sequence ${sequence.name} to ${nativePath}`);
        const [at, frame] = yield* Effect.tryPromise({ try: () => Promise.all([time ?? sequence.getPlayerPosition(), sequence.getFrameSize()]), catch: refused });
        yield* Effect.tryPromise({ try: () => Exporter.exportSequenceFrame(sequence, at, name, `${path.dirname(nativePath)}${path.sep}`, width ?? frame.width, height ?? frame.height), catch: refused }).pipe(Effect.filterOrFail(Predicate.isTruthy, () => refused()));
    });

    // --- [EVENTS]

    static readonly listen = (names: readonly Parameters<premierepro['EventManager']['addGlobalEventListener']>[0][], target?: Parameters<premierepro['EventManager']['addEventListener']>[0]) =>
        PremierePro.useSync(({ EventManager }) =>
            Stream.mergeAll(
                names.map((name) =>
                    listen<readonly [event?: object]>(`listener of ${name}`, {
                        add: (listener) => (target === undefined ? EventManager.addGlobalEventListener(name, listener) : EventManager.addEventListener(target, name, listener)),
                        remove: (listener) => (target === undefined ? EventManager.removeGlobalEventListener(name, listener) : EventManager.removeEventListener(target, name, listener)),
                    }).pipe(Stream.map(([event]) => ({ name, event }))),
                ),
                { concurrency: 'unbounded' },
            ),
        ).pipe(Stream.unwrap);
    static readonly events = PremierePro.useSync(({ Constants: { ProjectEvent, SequenceEvent } }) => PremierePro.listen([ProjectEvent.OPENED, ProjectEvent.ACTIVATED, ProjectEvent.CLOSED, SequenceEvent.ACTIVATED, SequenceEvent.CLOSED])).pipe(
        Stream.unwrap,
        Stream.map(({ name }) => ({ name: `${name}`, target: Option.none(), detail: Option.none() })),
    );

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ execute: PremierePro.execute, render: PremierePro.render, events: PremierePro.events }).pipe(Layer.provideMerge(Layer.effect(PremierePro, PremierePro.make)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PremierePro };
