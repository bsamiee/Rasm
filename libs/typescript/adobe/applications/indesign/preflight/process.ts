import { HostError } from '@rasm/object-model/errors';
import { Unmatched } from '@rasm/search/errors';
import { Array, Effect, flow, Option, Predicate, Result, Struct } from 'effect';
import { PreflightProcess } from '#/preflight/records.shared';
import type { Preflight } from '#/requests/records.shared';
import { InDesign } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const preflight = Effect.fn('preflight')(function* ({ document, profile }: Preflight) {
    const { app } = yield* InDesign;
    const targets = yield* Option.match(document, {
        onNone: () =>
            Effect.try({
                try: () =>
                    app.documents
                        .everyItem()
                        .getElements()
                        .filter((each) => !each.preflightOptions.preflightOff),
                catch: HostError.refused('live preflight of open documents'),
            }),
        onSome: (specifier) =>
            InDesign.resolve(specifier).pipe(
                Effect.filterOrElse(InDesign.document, () => Unmatched.of({ subject: 'open document', query: Option.some(specifier.path), candidates: Array.map(app.documents.everyItem().getElements(), (each) => each.toSpecifier()) })),
                Effect.map(Array.of),
            ),
    });
    return yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* (target) {
            const { preflightOff, preflightWorkingProfile } = target.preflightOptions;
            const profiles = [...app.preflightProfiles.everyItem().getElements(), ...target.preflightProfiles.everyItem().getElements()];
            const live = preflightOff ? Option.none() : Option.some(target.activeProcess);
            const requested = Option.orElse(profile, () => Option.flatMapNullishOr(live, Struct.get('appliedProfile'))).pipe(Option.getOrElse(() => preflightWorkingProfile));
            const chosen = yield* Predicate.isString(requested) ? Unmatched.single(profiles, { subject: 'preflight profile', query: Option.some(requested), names: (each) => [each.name] }) : Effect.succeed(requested);
            const refused = HostError.refused(`preflight of ${target.toSpecifier()} under ${chosen.name}`);
            const finished = Option.isNone(profile) ? Option.flatMap(live, flow(PreflightProcess.aggregated, Result.getSuccess)) : Option.none();
            const waited = Effect.acquireRelease(Effect.try({ try: () => app.preflightProcesses.add(target, chosen), catch: refused }), (process) => Effect.orDie(Effect.try({ try: () => process.remove(), catch: refused }))).pipe(
                Effect.tap((process) => Effect.try({ try: () => process.waitForProcess(), catch: refused })),
                Effect.flatMap(flow(PreflightProcess.aggregated, Result.mapError(refused), Effect.fromResult)),
                Effect.scoped,
            );
            return yield* Effect.all({ targetObject: InDesign.reference(target), appliedProfile: InDesign.reference(chosen), aggregatedResults: Option.match(finished, { onSome: Effect.succeed, onNone: () => waited }) });
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preflight };
