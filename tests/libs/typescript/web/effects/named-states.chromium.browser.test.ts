import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { NamedStates } from '@rasm/testing/web/named-states';

// --- [TESTS] ---------------------------------------------------------------------------

await NamedStates.suite(import.meta.glob('./**/*.cases.ts'));
