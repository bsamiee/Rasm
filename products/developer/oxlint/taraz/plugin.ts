import type { Plugin } from '@oxlint/plugins';
import { manifest } from '#/manifest';
import { declarations } from '#/rules/bindings/declarations';
import { functions } from '#/rules/bindings/functions';
import { arrays } from '#/rules/collections/arrays';
import { passes } from '#/rules/collections/passes';
import { conditions } from '#/rules/control-flow/conditions';
import { negations } from '#/rules/control-flow/negations';
import { options } from '#/rules/control-flow/options';
import { statements } from '#/rules/control-flow/statements';
import { failures } from '#/rules/effects/failures';
import { fibers } from '#/rules/effects/fibers';
import { generators } from '#/rules/effects/generators';
import { logging } from '#/rules/effects/logging';
import { platform } from '#/rules/effects/platform';
import { promises } from '#/rules/effects/promises';
import { resources } from '#/rules/effects/resources';
import { runtimes } from '#/rules/effects/runtimes';
import { streams } from '#/rules/effects/streams';
import { unions } from '#/rules/effects/unions';
import { exports } from '#/rules/modules/exports';
import { models } from '#/rules/schemas/models';
import { annotations } from '#/rules/types/annotations';
import { proofs } from '#/rules/types/proofs';
import { components } from '#/rules/web/components';
import { hosts } from '#/rules/web/hosts';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = {
    meta: { name: manifest.namespace },
    rules: {
        ...declarations,
        ...functions,
        ...arrays,
        ...passes,
        ...conditions,
        ...negations,
        ...options,
        ...statements,
        ...failures,
        ...fibers,
        ...generators,
        ...logging,
        ...platform,
        ...promises,
        ...resources,
        ...runtimes,
        ...streams,
        ...unions,
        ...exports,
        ...models,
        ...annotations,
        ...proofs,
        ...components,
        ...hosts,
    },
} satisfies Plugin;

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
