import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Config, Effect, type FileSystem, Option, type Path, Predicate, Record } from 'effect';
import { McpSchema } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const disjunction = new Intl.ListFormat('en', { type: 'disjunction' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Applications = {
    toolSpecs: Effect.gen(function* () {
        const [{ tools }, services] = yield* Effect.all([AdobeInstallation, Effect.context<AdobeInstallation | FileSystem.FileSystem | Path.Path>()]);
        return (application: typeof AdobeInstallation.Application.Type) => {
            const product = products[application.product];
            return Effect.provideContext(product !== undefined && 'tools' in product ? product.tools(application) : tools(application), services);
        };
    }),
    route: Effect.gen(function* () {
        const [{ currentOption }, { byBundle }] = yield* Effect.all([Target, ApplicationCatalog]);
        return Effect.fnUntraced(function* <Offer extends { readonly peer: { readonly application: UxpPeer['application'] } }>(offers: Array.NonEmptyReadonlyArray<Offer>) {
            const [target, catalog] = yield* Effect.all([currentOption, byBundle]);
            return yield* Effect.fromOption(
                Option.flatMap(target, ({ application }) => Array.findFirst(offers, ({ peer }) => UxpPeer.runsIn(application)(peer))),
                () => {
                    const names = Array.dedupe(offers.map(({ peer: { application } }) => (Predicate.isString(application) ? application : Option.match(Record.get(catalog, application.href), { onNone: () => application.href, onSome: ({ name }) => name }))));
                    return McpSchema.InvalidParams.make({ message: `target runs no plugin serving this call, served in ${disjunction.format(names)}` });
                },
            );
        });
    }),
    Registry: GlobalFlag.Setting('registry')({ flag: Flag.File('registry').pipe(Flag.withFallbackConfig(Config.String('registry')), Flag.withDescription('Adobe registry database of installed applications, that of Creative Cloud when absent'), Flag.optional) }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
