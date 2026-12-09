import { join } from 'node:path';
import { readJsonFile, workspaceRoot } from '@nx/devkit';
import { interpolate, readNxJsonFromDisk } from '@nx/devkit/internal';
import { defineConfig, type PlaywrightTestConfig } from '@playwright/test';
import { Array, Duration, Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.Struct({ name: Schema.String });
const Routed = Schema.Struct({ plugin: Schema.String, options: Schema.Struct({ outputPath: Schema.String }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = (home: string) =>
    defineConfig({
        reporter: [['html', { open: 'never' }]],
        timeout: Duration.toMillis(Duration.minutes(15)),
        use: { trace: 'retain-on-failure', screenshot: 'only-on-failure' },
        ...Option.flatMap(Schema.decodeUnknownOption(Named)(readJsonFile(join(home, 'package.json'))), ({ name }) =>
            Array.findFirst(readNxJsonFromDisk().plugins ?? [], (row) => Option.filter(Schema.decodeUnknownOption(Routed)(row), (decoded) => decoded.plugin === '@rasm/nx-playwright')).pipe(Option.map(({ options }) => join(workspaceRoot, interpolate(options.outputPath, { projectName: name })))),
        ).pipe(
            Option.map((folder): Pick<PlaywrightTestConfig, 'projects'> => ({
                projects: [
                    { name: 'test', testMatch: '**/*.spec.ts' },
                    {
                        name: 'media',
                        testMatch: '**/*.media.ts',
                        outputDir: join(folder, 'media'),
                        use: { deviceScaleFactor: 2, colorScheme: 'light', locale: 'en-US', timezoneId: 'UTC', trace: 'off', screenshot: 'off' },
                    },
                ],
            })),
            Option.getOrUndefined,
        ),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { config };
