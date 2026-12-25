import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Handle } from '@rasm/mcp/handle';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Cause, Config, Context, Duration, Effect, Exit, Layer, Option, Predicate, Record, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const disjunction = new Intl.ListFormat('en', { type: 'disjunction' });

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];

class Applications extends Context.Service<Applications>()('@rasm/atelier/applications', {
    make: Effect.gen(function* () {
        const [catalog, installation] = yield* Effect.all([ApplicationCatalog, AdobeInstallation]);
        const declared = yield* Cache.makeWith(
            Effect.fnUntraced(function* ({ href }: { readonly href: string; readonly version: Option.Option<string> }) {
                const row = yield* Effect.fromOption(Record.get(yield* catalog.byBundle, href), () => new Cause.NoSuchElementError(`application ${href}: not listed`));
                const product = products[row.product];
                return yield* product !== undefined && 'tools' in product ? product.tools(row) : installation.tools(row);
            }),
            { capacity: 64, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
        );
        return {
            toolSpecs: (row: Listed) => Cache.get(declared, { href: row.url.href, version: Option.firstSomeOf([row.build, row.version]) }),
            logs: (row: Listed) => Effect.map(installation.logs(row), Option.toArray),
            route: Effect.fnUntraced(function* <Offer extends { readonly peer: { readonly application: UxpPeer['application'] } }>(offers: Array.NonEmptyReadonlyArray<Offer>) {
                const [handle, known] = yield* Effect.all([Handle.current, catalog.byBundle]);
                const targeted = yield* handle.pipe(
                    Option.map((state) => state.get(Target)),
                    Effect.transposeOption,
                );
                const selected = Option.flatMap(targeted, Struct.get('target'));
                const target = selected.pipe(
                    Option.flatMap(({ bundle }) => Record.get(known, bundle)),
                    Option.flatMap((row) => Array.findFirst(offers, ({ peer }) => UxpPeer.runsIn(row)(peer))),
                );
                return yield* Effect.fromOption(target, () => {
                    const names = Array.dedupe(offers.map(({ peer: { application } }) => (Predicate.isString(application) ? application : Option.match(Record.get(known, application.href), { onNone: () => application.href, onSome: ({ name }) => name }))));
                    return McpSchema.InvalidParams.make({ message: `target runs no plugin serving this call, served in ${disjunction.format(names)}` });
                });
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly Registry = GlobalFlag.Setting('registry')({ flag: Flag.File('registry').pipe(Flag.withFallbackConfig(Config.String('registry')), Flag.withDefault('/Library/Application Support/Adobe/caps/hdpim.db'), Flag.withDescription('Adobe registry database of installed applications')) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
