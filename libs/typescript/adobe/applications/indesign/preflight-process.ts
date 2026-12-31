import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { lookup } from '@rasm/search/lookup';
import type indesign from 'adobe:indesign';
import { Array, Effect, flow, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { InDesign } from '#/application';
import type { Fields } from '#/fields';
import { InDesignObject } from '#/object';

// --- [TYPES] ---------------------------------------------------------------------------

class PreflightIssue extends Schema.Opaque<PreflightIssue>()(
    Schema.Struct({ label: Schema.String, page: Schema.optionalKey(Schema.String), info: Schema.optionalKey(Schema.String), details: Schema.Record(Schema.String, Schema.String), issues: Schema.Array(Schema.suspend((): Schema.Codec<PreflightIssue> => PreflightIssue)) }),
) {}

class PreflightProcess extends Schema.Opaque<PreflightProcess>()(
    Schema.TaggedStruct('PreflightProcess', { targetObject: Specifier.Reference, appliedProfile: Schema.OptionFromOptionalKey(Specifier.Reference), aggregatedResults: Schema.Result(Schema.Array(PreflightIssue), Schema.Defect()) } satisfies Fields<indesign.PreflightProcess>),
) {
    static readonly Result = Schema.Struct({ targetObject: Specifier.Reference, appliedProfile: Specifier.Reference, aggregatedResults: Schema.Array(PreflightIssue) });

    static readonly readIssues = (process: indesign.PreflightProcess) => Result.try(() => nestIssues(process.aggregatedResults[2]));

    static readonly run = Effect.fn('PreflightProcess.run')(function* ({ document, profile }: { readonly document?: indesign.Document | undefined; readonly profile?: string | undefined } = {}) {
        const { app } = yield* InDesign;
        const openDocuments = Effect.try({
            try: () =>
                app.documents
                    .everyItem()
                    .getElements()
                    .filter((each) => !each.preflightOptions.preflightOff),
            catch: ObjectModelError.refused('live preflight of open documents'),
        });
        const targets = document === undefined ? yield* openDocuments : [document];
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
                const appliedProfile = yield* Predicate.isString(requested) ? lookup(profiles, { subject: 'preflight profile', name: requested, names: (each) => [each.name] }) : Effect.succeed(requested);
                const refusal = ObjectModelError.refused(`preflight of ${target.toSpecifier()} under ${appliedProfile.name}`);
                const liveIssues = profile === undefined ? Option.flatMap(live, flow(PreflightProcess.readIssues, Result.getSuccess)) : Option.none();
                const runProcess = Effect.acquireRelease(Effect.try({ try: () => app.preflightProcesses.add(target, appliedProfile), catch: refusal }), (process) => Effect.orDie(Effect.try({ try: () => process.remove(), catch: refusal }))).pipe(
                    Effect.tap((process) => Effect.try({ try: () => process.waitForProcess(), catch: refusal })),
                    Effect.flatMap(flow(PreflightProcess.readIssues, Result.mapError(refusal), Effect.fromResult)),
                    Effect.scoped,
                );
                return yield* Effect.all({ targetObject: new InDesignObject({ object: target }).reference, appliedProfile: new InDesignObject({ object: appliedProfile }).reference, aggregatedResults: Option.match(liveIssues, { onSome: Effect.succeed, onNone: () => runProcess }) });
            }),
        );
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const nestIssues = (rows: readonly indesign.PreflightAggregatedError[]): readonly PreflightIssue[] => {
    const siblings = Array.filterMap(rows, (row, index) => (row[0] === rows[0]?.[0] ? Result.succeed({ row, index }) : Result.failVoid));
    return Array.map(siblings, ({ row: [, label, page, info, details], index }, position) => ({
        label,
        ...Record.getSomes({ page: Option.liftPredicate(page, String.isNonEmpty), info: Option.liftPredicate(info, String.isNonEmpty) }),
        details: Record.fromEntries(details),
        issues: nestIssues(rows.slice(index + 1, siblings[position + 1]?.index)),
    }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PreflightProcess };
