import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Config, Context, Duration, Effect, Exit, Layer, Option, Predicate, Record } from 'effect';
import { McpSchema } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const disjunction = new Intl.ListFormat('en', { type: 'disjunction' });

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];

class Applications extends Context.Service<Applications>()('@rasm/atelier/applications', {
    make: Effect.gen(function* () {
        const { tools } = yield* AdobeInstallation;
        const declared = yield* Cache.makeWith(
            Effect.fnUntraced(function* (row: Listed) {
                const product = products[row.product];
                return yield* product !== undefined && 'tools' in product ? product.tools(row) : tools(row);
            }),
            { capacity: 64, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
        );
        return { toolSpecs: (row: Listed) => Cache.get(declared, row) };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly route = Effect.gen(function* () {
        const [{ held }, { byBundle }] = yield* Effect.all([Target, ApplicationCatalog]);
        return Effect.fnUntraced(function* <Offer extends { readonly peer: { readonly application: UxpPeer['application'] } }>(offers: Array.NonEmptyReadonlyArray<Offer>) {
            const [target, known] = yield* Effect.all([held, byBundle]);
            return yield* Effect.fromOption(
                Option.flatMap(target, ({ application }) => Array.findFirst(offers, ({ peer }) => UxpPeer.runsIn(application)(peer))),
                () => {
                    const names = Array.dedupe(offers.map(({ peer: { application } }) => (Predicate.isString(application) ? application : Option.match(Record.get(known, application.href), { onNone: () => application.href, onSome: ({ name }) => name }))));
                    return McpSchema.InvalidParams.make({ message: `target runs no plugin serving this call, served in ${disjunction.format(names)}` });
                },
            );
        });
    });
    static readonly Registry = GlobalFlag.Setting('registry')({ flag: Flag.File('registry').pipe(Flag.withFallbackConfig(Config.String('registry')), Flag.withDefault('/Library/Application Support/Adobe/caps/hdpim.db'), Flag.withDescription('Adobe registry database of installed applications')) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
