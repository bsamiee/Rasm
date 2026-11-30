import nx from '@nx/eslint-plugin';
import { defineConfig, globalIgnores } from 'eslint/config';
import { meta, parseForESLint } from 'jsonc-eslint-parser';

// --- [ESLINT] --------------------------------------------------------------------------

export default defineConfig(globalIgnores(['**/*.{js,mjs,cjs}']), nx.configs['flat/base'], { files: ['**/{executors,generators,migrations}.json'], languageOptions: { parser: { meta, parseForESLint } }, rules: { '@nx/nx-plugin-checks': 'error' } });
