import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import type indesign from 'adobe:indesign';
import { Array, Effect, flow, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { InDesign } from '#/application';
import type { Fields } from '#/fields';
import { InDesignObject } from '#/object';

// --- [TYPES] ---------------------------------------------------------------------------

class PreflightIssue extends Schema.Opaque<PreflightIssue>()(
    Schema.Struct({ label: Schema.String, page: Schema.optionalKey(Schema.String), info: Schema.optionalKey(Schema.String), details: Schema.Record(Schema.String, Schema.String), rows: Schema.Array(Schema.suspend((): Schema.Codec<PreflightIssue> => PreflightIssue)) }),
) {}

const nest = (rows: readonly indesign.PreflightAggregatedError[]): readonly PreflightIssue[] => {
    const heads = Array.filterMap(rows, (row, index) => (row[0] === rows[0]?.[0] ? Result.succeed({ row, index }) : Result.failVoid));
    return Array.map(heads, ({ row: [, label, page, info, details], index }, position) => ({
        label,
        ...Record.getSomes({ page: Option.liftPredicate(page, String.isNonEmpty), info: Option.liftPredicate(info, String.isNonEmpty) }),
        details: Record.fromEntries(details),
        rows: nest(rows.slice(index + 1, Option.match(Array.get(heads, position + 1), { onNone: () => rows.length, onSome: Struct.get('index') }))),
    }));
};

class PreflightProcess extends Schema.Opaque<PreflightProcess>()(
    Schema.TaggedStruct('PreflightProcess', { targetObject: Specifier.Reference, appliedProfile: Schema.OptionFromOptionalKey(Specifier.Reference), aggregatedResults: Schema.Result(Schema.Array(PreflightIssue), Schema.Defect()) } satisfies Fields<indesign.PreflightProcess>),
) {
    static readonly Run = Schema.Struct({ targetObject: Specifier.Reference, appliedProfile: Specifier.Reference, aggregatedResults: Schema.Array(PreflightIssue) });
    static readonly aggregated = (process: indesign.PreflightProcess) => Result.try(() => nest(process.aggregatedResults[2]));
    static readonly run = Effect.fn('preflight')(function* ({ document, profile }: { readonly document?: indesign.Document | undefined; readonly profile?: string | undefined } = {}) {
        const { app } = yield* InDesign;
        const listed = Effect.try({
            try: () =>
                app.documents
                    .everyItem()
                    .getElements()
                    .filter((each) => !each.preflightOptions.preflightOff),
            catch: ObjectModelError.refused('live preflight of open documents'),
        });
        const targets = document === undefined ? yield* listed : [document];
        return yield* Effect.forEach(
            targets,
            Effect.fnUntraced(function* (target) {
                const { preflightOff, preflightWorkingProfile } = target.preflightOptions;
                const profiles = [...app.preflightProfiles.everyItem().getElements(), ...target.preflightProfiles.everyItem().getElements()];
                const live = preflightOff ? Option.none() : Option.some(target.activeProcess);
                const requested =
                    profile ??
                    live.pipe(
                        Option.flatMapNullishOr(Struct.get('appliedProfile')),
                        Option.getOrElse(() => preflightWorkingProfile),
                    );
                const chosen = yield* Predicate.isString(requested) ? SearchError.single(profiles, { subject: 'preflight profile', query: Option.some(requested), names: (each) => [each.name] }) : Effect.succeed(requested);
                const refused = ObjectModelError.refused(`preflight of ${target.toSpecifier()} under ${chosen.name}`);
                const finished = profile === undefined ? Option.flatMap(live, flow(PreflightProcess.aggregated, Result.getSuccess)) : Option.none();
                const waited = Effect.acquireRelease(Effect.try({ try: () => app.preflightProcesses.add(target, chosen), catch: refused }), (process) => Effect.orDie(Effect.try({ try: () => process.remove(), catch: refused }))).pipe(
                    Effect.tap((process) => Effect.try({ try: () => process.waitForProcess(), catch: refused })),
                    Effect.flatMap(flow(PreflightProcess.aggregated, Result.mapError(refused), Effect.fromResult)),
                    Effect.scoped,
                );
                return yield* Effect.all({ targetObject: new InDesignObject({ object: target }).reference, appliedProfile: new InDesignObject({ object: chosen }).reference, aggregatedResults: Option.match(finished, { onSome: Effect.succeed, onNone: () => waited }) });
            }),
        );
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PreflightProcess };
