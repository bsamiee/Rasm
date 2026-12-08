import { join } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { defineConfig, type PlaywrightTestConfig } from '@playwright/test';
import { Duration, Option, Schema } from 'effect';
import { outputPath } from '#/output-path';

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.Struct({ name: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

const config = (home: string) =>
    defineConfig({
        reporter: [['html', { open: 'never' }]],
        timeout: Duration.toMillis(Duration.minutes(15)),
        use: { trace: 'retain-on-failure', screenshot: 'only-on-failure' },
        ...Option.flatMap(Schema.decodeUnknownOption(Named)(readJsonFile(join(home, 'package.json'))), ({ name }) => outputPath('@rasm/nx-playwright', name)).pipe(
            Option.map((folder): Pick<PlaywrightTestConfig, 'projects'> => ({
                projects: [
                    { name: 'test' },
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
