import { PremierePro } from '@rasm/premierepro/application';
import { premierePro } from '@rasm/testing-adobe/contracts/premiere-pro';
import { Layer } from 'effect';
import { FakePremierePro } from '#/fake-premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

premierePro.onDouble(Layer.effect(PremierePro, PremierePro.make).pipe(Layer.provideMerge(Layer.effect(FakePremierePro, FakePremierePro.make))), { execute: PremierePro.execute, state: FakePremierePro.useSync(({ sequences: [, sequence] }) => ({ project: 'edit', sequence: sequence.guid.toString() })) });
