import type { AAFExportOptions, Action, Project, premierepro, Sequence, TickTime } from '@adobe/premierepro';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { hostEvents } from '@rasm/object-model/host-events';
import { HostObject } from '@rasm/object-model/host-object';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Array, Context, Effect, Layer, MutableRef, Option, Predicate, Schema, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Module = HostObject(Struct.Record(['Project', 'EncoderManager', 'Exporter', 'ProjectConverter', 'EventManager', 'Constants'] satisfies readonly (keyof premierepro)[], Schema.Unknown), (module): module is premierepro => Predicate.isObjectKeyword(module));

class PremierePro extends Context.Service<PremierePro>()('@rasm/premierepro/application/PremierePro', { make: UxpHost.require('premierepro', Module) }) {
    // --- [OBJECTS]

    static readonly activeProject = PremierePro.use(({ Project: projects }) => Effect.tryPromise({ try: () => projects.getActiveProject(), catch: ObjectModelError.refused('active project') })).pipe(Effect.map((project: Project | null) => Option.fromNullOr(project)));
    static readonly snapshot = Effect.gen(function* () {
        const [{ Project: projects }, project] = yield* Effect.all([PremierePro, PremierePro.activeProject]);
        const active = Option.getOrUndefined(project);
        const sequencesOf = (open: Project) => Effect.tryPromise({ try: () => open.getSequences(), catch: ObjectModelError.refused(`sequences of project ${open.name}`) });
        const sequences = yield* Option.match(project, { onNone: () => Effect.succeed(Array.empty<Sequence>()), onSome: sequencesOf });
        const open = yield* Effect.try({ try: () => projects.getOpenProjects(), catch: ObjectModelError.refused('open projects') });
        const [otherSequences] = yield* Effect.partition(
            open.filter(({ guid }) => guid.toString() !== active?.guid.toString()),
            sequencesOf,
            { concurrency: 'unbounded' },
        );
        const sequenceByGuid = new Map([...otherSequences.flat(), ...sequences].map((sequence) => [sequence.guid.toString(), sequence]));
        const containment = new Containment(
            { project: active },
            { project: Containment.kind({ property: (root: { readonly project: Project | undefined }) => root.project }), sequence: Containment.kind({ items: () => sequences, key: { guid: Struct.get('guid') }, by: { guid: (_, guid) => sequenceByGuid.get(`${guid}`) }, owner: () => active }) },
        );
        return { containment, sequences };
    });

    static readonly resolveSequence = Effect.fnUntraced(function* (target: Specifier) {
        const { containment } = yield* PremierePro.snapshot;
        return yield* Effect.filterOrFail(
            containment.resolve(target),
            (object): object is Sequence => Predicate.hasProperty(object, 'getPlayerPosition' satisfies keyof Sequence),
            () => SearchError.from({ _tag: 'Missing' }, 'sequence', { query: target.path })(),
        );
    });

    // --- [EXECUTION]

    static readonly execute = (code: string) => Effect.flatMap(PremierePro.snapshot, ({ containment }) => containment.evaluate(code));
    static readonly commit = Effect.fnUntraced(function* (label: string, plan: (project: Project) => readonly { readonly subject: string; readonly action: Action }[], { project: target }: { readonly project?: Project | undefined } = {}) {
        const project = target ?? (yield* Effect.flatMap(PremierePro.activeProject, Effect.fromOption(SearchError.from({ _tag: 'Missing' }, 'active project'))));
        const refusal = ObjectModelError.refused(label);
        const declined = yield* Effect.try({
            try: () => {
                const declinedSubjects = MutableRef.make<readonly string[]>([]);
                project.lockedAccess(() => {
                    const steps = plan(project);
                    const executed = project.executeTransaction((compound) => {
                        MutableRef.set(declinedSubjects, steps.filter(({ action }) => !compound.addAction(action)).map(Struct.get('subject')));
                    }, label);
                    MutableRef.update(declinedSubjects, (subjects) => (executed ? subjects : steps.map(Struct.get('subject'))));
                });
                return MutableRef.get(declinedSubjects);
            },
            catch: refusal,
        });
        yield* Array.match(declined, { onEmpty: () => Effect.void, onNonEmpty: (subjects) => refusal({ declined: subjects }) });
    });

    // --- [EXPORTS]

    static readonly exportSequence = Effect.fnUntraced(function* (
        target: Specifier,
        { nativePath }: Pick<File, 'nativePath'>,
        { preset, area = 'FULL', type = 'IMMEDIATELY' }: { readonly preset?: string | undefined; readonly area?: keyof premierepro['Constants']['ExportArea'] | undefined; readonly type?: keyof premierepro['Constants']['ExportType'] | undefined } = {},
    ) {
        const [{ EncoderManager, Constants: constants }, sequence] = yield* Effect.all([PremierePro, PremierePro.resolveSequence(target)]);
        yield* confirm(`export of sequence ${sequence.name} to ${nativePath}`, () => EncoderManager.getManager().exportSequenceWithArea(sequence, constants.ExportType[type], { outputFile: nativePath, exportArea: constants.ExportArea[area], ...(preset !== undefined && { presetFile: preset }) }));
    });
    static readonly exportTimeline = Effect.fnUntraced(function* (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, format: 'FinalCutProXML' | 'OpenTimelineIO' | AAFExportOptions = 'OpenTimelineIO') {
        const [{ ProjectConverter }, sequence] = yield* Effect.all([PremierePro, PremierePro.resolveSequence(target)]);
        const [name, write] = Predicate.isString(format) ? [format, () => ProjectConverter[`exportAs${format}`](sequence, nativePath, true)] : ['AAF', () => ProjectConverter.exportAAF(sequence, nativePath, format)];
        yield* confirm(`${name} of sequence ${sequence.name} to ${nativePath}`, write);
    });
    static readonly render = Effect.fnUntraced(function* (target: Specifier, { name, nativePath }: Pick<File, 'name' | 'nativePath'>, { time, width, height }: { readonly time?: TickTime | undefined; readonly width?: number | undefined; readonly height?: number | undefined } = {}) {
        const [{ Exporter }, sequence] = yield* Effect.all([PremierePro, PremierePro.resolveSequence(target)]);
        const [position, frame] = yield* Effect.tryPromise({ try: () => Promise.all([time ?? sequence.getPlayerPosition(), sequence.getFrameSize()]), catch: ObjectModelError.refused(`frame of sequence ${sequence.name}`) });
        const size = { width: width ?? Math.round((height ?? frame.height) * (frame.width / frame.height)), height: height ?? Math.round((width ?? frame.width) * (frame.height / frame.width)) };
        yield* confirm(`exportSequenceFrame of sequence ${sequence.name} to ${nativePath}`, () => Exporter.exportSequenceFrame(sequence, position, name, nativePath.slice(0, -name.length), size.width, size.height));
    });

    // --- [EVENTS]

    static readonly listen = (names: readonly Parameters<premierepro['EventManager']['addGlobalEventListener']>[0][], target?: Parameters<premierepro['EventManager']['addEventListener']>[0]) =>
        PremierePro.useSync(({ EventManager }) => {
            const [add, remove] = target === undefined ? [EventManager.addGlobalEventListener.bind(EventManager), EventManager.removeGlobalEventListener.bind(EventManager)] : [EventManager.addEventListener.bind(EventManager, target), EventManager.removeEventListener.bind(EventManager, target)];
            return Stream.mergeAll(
                names.map((name) => hostEvents<readonly [event?: object]>(`listener of ${name}`, { add: (listener) => add(name, listener), remove: (listener) => remove(name, listener) }).pipe(Stream.map(([event]) => ({ name, event })))),
                { concurrency: 'unbounded' },
            );
        }).pipe(Stream.unwrap);
    static readonly events = PremierePro.useSync(({ Constants: { ProjectEvent, SequenceEvent } }) => PremierePro.listen([ProjectEvent.OPENED, ProjectEvent.ACTIVATED, ProjectEvent.CLOSED, SequenceEvent.ACTIVATED, SequenceEvent.CLOSED])).pipe(
        Stream.unwrap,
        Stream.map(({ name }) => ({ name: `${name}`, target: Option.none(), detail: Option.none() })),
    );

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ execute: PremierePro.execute, render: PremierePro.render, events: PremierePro.events }).pipe(Layer.provideMerge(Layer.effect(PremierePro, PremierePro.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const confirm = (subject: string, ask: () => Promise<boolean>) => {
    const refusal = ObjectModelError.refused(subject);
    return Effect.tryPromise({ try: ask, catch: refusal }).pipe(
        Effect.filterOrFail(Predicate.isTruthy, () => refusal()),
        Effect.asVoid,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PremierePro };
