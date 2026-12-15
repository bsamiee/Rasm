import { benchmarkProvider } from '#/provider';
import { Sampler } from '#/sampler';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default benchmarkProvider(() => Sampler.bare);
