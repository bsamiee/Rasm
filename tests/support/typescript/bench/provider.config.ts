import { benchmarkProvider } from '#/bench/provider';
import { Sampler } from '#/bench/sampler';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default benchmarkProvider(() => Sampler.bare);
