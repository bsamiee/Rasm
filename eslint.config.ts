import nx from '@nx/eslint-plugin';
import { defineConfig, globalIgnores } from 'eslint/config';
import { meta, parseForESLint } from 'jsonc-eslint-parser';

// --- [ESLINT] --------------------------------------------------------------------------

export default defineConfig(globalIgnores(['**/*.{js,mjs,cjs}']), { files: ['**/{executors,generators,migrations}.json'], plugins: { '@nx': nx }, languageOptions: { parser: { meta, parseForESLint } }, rules: { '@nx/nx-plugin-checks': 'error' } });
