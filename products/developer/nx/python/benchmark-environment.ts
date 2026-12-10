// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_ENVIRONMENT = {
    PYTHONHASHSEED: '0',
    OMP_NUM_THREADS: '1',
    OPENBLAS_NUM_THREADS: '1',
    VECLIB_MAXIMUM_THREADS: '1',
    OIIO_THREADS: '1',
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { BENCHMARK_ENVIRONMENT };
