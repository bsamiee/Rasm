import { HostError } from '@rasm/object-model/host-error';
import { Unmatched } from '@rasm/search/errors';
import type { Document, PreflightAggregatedError, PreflightProcess } from 'adobe:indesign';
import { Array, Effect, flow, Option, Predicate, Record, Result, String, Struct } from 'effect';
import type { Issue } from '#/preflight/records.shared';
import { InDesign } from '#/scripting/application';
import { reference } from '#/scripting/specifiers';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nestIssues = (rows: readonly PreflightAggregatedError[]): readonly Issue[] => {
    const heads = Array.filterMap(rows, (row, index) => (row[0] === rows[0]?.[0] ? Result.succeed({ row, index }) : Result.failVoid));
    return Array.map(heads, ({ row: [, label, page, , details], index }, position) => ({
        label,
        ...Record.getSomes({ page: Option.liftPredicate(page, String.isNonEmpty) }),
        details: Record.fromEntries(details),
        rows: nestIssues(rows.slice(index + 1, Option.match(Array.get(heads, position + 1), { onNone: () => rows.length, onSome: Struct.get('index') }))),
    }));
};
const readAggregated = (process: PreflightProcess) => Result.try(() => nestIssues(process.aggregatedResults[2]));
const livePreflight = InDesign.use(({ app }) =>
    Effect.try({
        try: () =>
            app.documents
                .everyItem()
                .getElements()
                .filter((each) => !each.preflightOptions.preflightOff),
        catch: HostError.refused('live preflight of open documents'),
    }),
);
const preflight = Effect.fn('preflight')(function* (targets: readonly Document[], profile: Option.Option<string>) {
    const { app } = yield* InDesign;
    return yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* (target) {
            const { preflightOff, preflightWorkingProfile } = target.preflightOptions;
            const profiles = [...app.preflightProfiles.everyItem().getElements(), ...target.preflightProfiles.everyItem().getElements()];
            const live = preflightOff ? Option.none() : Option.some(target.activeProcess);
            const requested = Option.orElse(profile, () => Option.flatMapNullishOr(live, Struct.get('appliedProfile'))).pipe(Option.getOrElse(() => preflightWorkingProfile));
            const chosen = yield* Predicate.isString(requested) ? Unmatched.single(profiles, { subject: 'preflight profile', query: Option.some(requested), names: (each) => [each.name] }) : Effect.succeed(requested);
            const refused = HostError.refused(`preflight of ${target.toSpecifier()} under ${chosen.name}`);
            const finished = Option.isNone(profile) ? Option.flatMap(live, flow(readAggregated, Result.getSuccess)) : Option.none();
            const waited = Effect.acquireRelease(Effect.try({ try: () => app.preflightProcesses.add(target, chosen), catch: refused }), (process) => Effect.orDie(Effect.try({ try: () => process.remove(), catch: refused }))).pipe(
                Effect.tap((process) => Effect.try({ try: () => process.waitForProcess(), catch: refused })),
                Effect.flatMap(flow(readAggregated, Result.mapError(refused), Effect.fromResult)),
                Effect.scoped,
            );
            return yield* Effect.all({ targetObject: reference(target), appliedProfile: reference(chosen), aggregatedResults: Option.match(finished, { onSome: Effect.succeed, onNone: () => waited }) });
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { livePreflight, preflight, readAggregated };
