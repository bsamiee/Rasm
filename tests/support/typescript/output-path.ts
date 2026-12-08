import { join } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { interpolate, readNxJsonFromDisk } from '@nx/devkit/internal';
import { Array, Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Routed = Schema.Struct({ plugin: Schema.String, options: Schema.Struct({ outputPath: Schema.String }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const outputPath = (plugin: string, projectName: string) =>
    Array.findFirst(readNxJsonFromDisk().plugins ?? [], (row) => Option.filter(Schema.decodeUnknownOption(Routed)(row), (decoded) => decoded.plugin === plugin)).pipe(Option.map(({ options }) => join(workspaceRoot, interpolate(options.outputPath, { projectName }))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { outputPath };
