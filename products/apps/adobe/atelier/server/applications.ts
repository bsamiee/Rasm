import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Target } from '@rasm/automation-tools/target';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Instance } from '@rasm/macos-automation/application/instance';
import { Upstream } from '@rasm/mcp/upstream';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Config, Effect, type FileSystem, Option, type Path, Predicate } from 'effect';
import { McpSchema } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const disjunction = new Intl.ListFormat('en', { type: 'disjunction' });

// --- [TYPES] ---------------------------------------------------------------------------

interface Peer {
    readonly application: UxpPeer['application'];
    readonly instance?: Instance['instance'];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const internalError = ({ message }: Error) => McpSchema.InternalError.make({ message });
const selection = Effect.map(Effect.all([Target, ApplicationCatalog]), ([{ currentOption }, { byBundle }]) => ({ currentOption: Effect.mapError(currentOption, internalError), byBundle: Effect.mapError(byBundle, internalError) }));

const Applications = {
    toolSpecs: Effect.gen(function* () {
        const [{ tools }, services] = yield* Effect.all([AdobeInstallation, Effect.context<AdobeInstallation | FileSystem.FileSystem | Path.Path>()]);
        return (application: typeof AdobeInstallation.Application.Type) => {
            const product = products[application.product];
            return Effect.provideContext(product !== undefined && 'tools' in product ? product.tools(application) : tools(application), services);
        };
    }),

    bind: Effect.map(selection, ({ currentOption, byBundle }) => <P extends Peer>(source: Upstream<P>, owner: Effect.Effect<Instance, Error>) => {
        const ready = Effect.gen(function* () {
            const selected = yield* currentOption;
            const { instance, url, identifier } = yield* Effect.mapError(owner, internalError);
            const product = Option.isSome(selected) && selected.value.instance !== instance ? (yield* byBundle)[url.href]?.product : undefined;
            return yield* Option.exists(selected, (target) => target.instance !== instance && (target.application.identifier === identifier || target.application.product === product || UxpPeer.runsIn(target.application)(source.peer)))
                ? Effect.fail(McpSchema.InvalidParams.make({ message: `${source.label}: select process ${instance} to call this server` }))
                : Effect.annotateCurrentSpan({ instance });
        });

        return new Upstream<P>({
            ...source,
            callTool: (...args) => Effect.andThen(ready, () => source.callTool(...args)),
            readResource: (uri) => Effect.andThen(ready, () => source.readResource(uri)),
            getPrompt: (...args) => Effect.andThen(ready, () => source.getPrompt(...args)),
            complete: (payload) => Effect.andThen(ready, () => source.complete(payload)),
        });
    }),

    route: Effect.gen(function* () {
        const { currentOption, byBundle } = yield* selection;
        return Effect.fnUntraced(function* <Offer extends { readonly peer: Peer }>(offers: Array.NonEmptyReadonlyArray<Offer>) {
            const target = yield* currentOption;
            const selected = Option.flatMap(target, ({ application, instance }) => Array.findFirst(offers, ({ peer }) => (peer.instance === undefined || peer.instance === instance) && UxpPeer.runsIn(application)(peer)));

            return yield* Option.match(selected, {
                onSome: Effect.succeed,
                onNone: () =>
                    Effect.flatMap(byBundle, (catalog) => {
                        const names = Array.dedupe(
                            offers.map(({ peer: { application, instance } }) => {
                                const name = Predicate.isString(application) ? application : (catalog[application.href]?.name ?? application.href);
                                return instance === undefined ? name : `${name} (${instance})`;
                            }),
                        );
                        return Effect.fail(McpSchema.InvalidParams.make({ message: `Select a process serving this call in ${disjunction.format(names)}` }));
                    }),
            });
        });
    }),

    Registry: GlobalFlag.Setting('registry')({ flag: Flag.File('registry').pipe(Flag.withFallbackConfig(Config.String('registry')), Flag.withDescription('Adobe registry database of installed applications, that of Creative Cloud when absent'), Flag.optional) }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
