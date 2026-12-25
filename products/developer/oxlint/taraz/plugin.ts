import type { Plugin } from '@oxlint/plugins';
import { manifest } from '#/manifest';
import { declarations } from '#/rules/bindings/declarations';
import { functions } from '#/rules/bindings/functions';
import { arrays } from '#/rules/collections/arrays';
import { passes } from '#/rules/collections/passes';
import { conditions } from '#/rules/control-flow/conditions';
import { statements } from '#/rules/control-flow/statements';
import { variants } from '#/rules/control-flow/variants';
import { errors } from '#/rules/effects/errors';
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
import { assertions } from '#/rules/types/assertions';
import { components } from '#/rules/web/components';
import { hosts } from '#/rules/web/hosts';

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = {
    meta: { name: manifest.namespace },
    rules: { ...declarations, ...functions, ...arrays, ...passes, ...conditions, ...variants, ...statements, ...errors, ...fibers, ...generators, ...logging, ...platform, ...promises, ...resources, ...runtimes, ...streams, ...unions, ...exports, ...models, ...annotations, ...assertions, ...components, ...hosts },
} satisfies Plugin;

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
