import type { ProductRegistry } from '@rasm/adobe-installation/registry.node';
import { Context, Effect, FileSystem, Glob, Option, Path, PathFilter } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BETA = /\bBeta\b/u;

// --- [SERVICES] ------------------------------------------------------------------------

class PreferencesFolder extends Context.Service<PreferencesFolder, string>()('@rasm/adobe-installation/preferences.node/PreferencesFolder') {
    static readonly files = Effect.fnUntraced(function* (product: Pick<Effect.Success<ReturnType<typeof ProductRegistry.fromInstallations>>[number], 'url' | 'channel'>, pattern: string) {
        const [files, path, folder] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PreferencesFolder]);
        const bundle = yield* path.fromFileUrl(product.url);
        const found = yield* files.glob(PathFilter.select(`${Glob.escape(path.basename(bundle, '.app'))} *Settings/${pattern}`, { dot: true }), { root: folder });
        return found.filter((each) => BETA.test(each.split(path.sep, 1).join('')) === Option.contains(product.channel, 'beta')).map((each) => path.join(folder, each));
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PreferencesFolder };
