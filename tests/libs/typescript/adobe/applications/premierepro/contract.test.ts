import { PremierePro } from '@rasm/premierepro/application';
import { premiereProContract } from '@rasm/testing-adobe/contracts/premiere-pro';
import { FakePremierePro } from '#/fake-premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

premiereProContract.onFake(FakePremierePro.layer, { execute: PremierePro.execute, state: FakePremierePro.useSync(({ sequences: [, sequence] }) => ({ project: 'edit', sequence: sequence.guid.toString() })) });
