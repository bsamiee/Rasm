import { PremierePro } from '@rasm/premierepro/application';
import { Layer } from 'effect';
import { conformance } from '#/conformance';
import { FakePremierePro } from '#/fake-premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

conformance.onDouble(Layer.effect(PremierePro, PremierePro.make).pipe(Layer.provideMerge(Layer.effect(FakePremierePro, FakePremierePro.make))), { execute: PremierePro.execute, state: FakePremierePro.useSync(({ sequences: [, sequence] }) => ({ project: 'edit', sequence: sequence.guid.toString() })) });
