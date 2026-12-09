import { Context, Effect, FileSystem, Glob, Option, Path, PathFilter } from 'effect';
import type { ProductRegistry } from '#/product-registry';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BETA = /\bBeta\b/u;

// --- [SERVICES] ------------------------------------------------------------------------

class PreferencesFolder extends Context.Service<PreferencesFolder, string>()('@rasm/adobe-installation/preferences-folder/PreferencesFolder') {
    static readonly findFiles = Effect.fnUntraced(function* (product: Pick<Effect.Success<ReturnType<typeof ProductRegistry.fromInstallations>>[number], 'url' | 'channel'>, pattern: string) {
        const [files, path, folder] = yield* Effect.all([FileSystem.FileSystem, Path.Path, PreferencesFolder]);
        const bundle = path.basename(yield* path.fromFileUrl(product.url), '.app');
        const isBeta = Option.match(product.channel, { onNone: () => BETA.test(bundle), onSome: (channel) => channel === 'beta' });
        const entries = yield* files.glob(PathFilter.select([PathFilter.include(`${Glob.escape(bundle)} *Settings/${pattern}`, { dot: true }), PathFilter.exclude({ match: (entry) => !entry.includes('/') && BETA.test(entry) !== isBeta }, { directoryOnly: true })]), { root: folder });
        return entries.map((entry) => path.join(folder, entry));
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PreferencesFolder };
