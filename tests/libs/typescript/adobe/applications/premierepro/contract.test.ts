import { PremierePro } from '@rasm/premierepro/application';
import { premierePro } from '@rasm/testing-adobe/contracts/premiere-pro';
import { Layer } from 'effect';
import { FakePremierePro } from '#/fake-premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

premierePro.onDouble(PremierePro.layer.pipe(Layer.provideMerge(FakePremierePro.layer)), { execute: PremierePro.execute, state: FakePremierePro.useSync(({ sequences: [, sequence] }) => ({ project: 'edit', sequence: sequence.guid.toString() })) });
