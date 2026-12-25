import { stripVTControlCharacters } from 'node:util';
import type { Plugin, Rolldown } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const DEPENDENCY_CODES: ReadonlySet<Rolldown.RolldownLog['code']> = new Set(['CIRCULAR_DEPENDENCY', 'EVAL', 'MODULE_LEVEL_DIRECTIVE']);
const NODE_MODULES = /(?:^|[\/\\])node_modules(?:[\/\\]|$)/v;

// --- [COMPOSITION] ---------------------------------------------------------------------

const buildDefaults = ({ allow = () => false }: { readonly allow?: ((log: Rolldown.RolldownLog) => boolean) | undefined } = {}): Plugin => {
    const plugin: Plugin = {
        name: '@rasm/vite/build-defaults',
        apply: 'build',
        sharedDuringBuild: true,
        config: () => ({ worker: { plugins: () => [plugin] } }),
        configResolved({ logger }) {
            const warn = (text: string) => {
                const message = stripVTControlCharacters(text).trim();
                return allow({ message }) || this.error(message);
            };
            Object.assign(logger, { warn, warnOnce: warn });
        },
        options: (options) => ({ ...options, checks: { circularDependency: true, bundlerTimings: false, ...options.checks } }),
        onLog: {
            order: 'pre',
            handler(level, log) {
                const modules = [log.id ?? [], log.ids ?? []].flat();
                const accepted = (DEPENDENCY_CODES.has(log.code) && modules.length > 0 && modules.every((id) => NODE_MODULES.test(id))) || allow(log);
                return level === 'warn' ? !accepted && this.error(log) : null;
            },
        },
    };
    return plugin;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildDefaults };
