use core::iter;
use core::num::NonZero;

use derive_where::derive_where;
use fidget::render::{CancelToken, ThreadPool};
use fidget::shape::ShapeVars;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelRefMutIterator as _, ParallelIterator as _};
use rayon::slice::{ParallelSlice as _, ParallelSliceMut as _};

use crate::ImplicitError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive_where(Debug)]
pub struct Evaluation<'caller> {
    pub batch: NonZero<usize>,
    #[derive_where(skip)]
    pub threads: Option<&'caller ThreadPool> = Some(&ThreadPool::Global),
    pub vars: Option<&'caller ShapeVars<f32>> = None,
    #[derive_where(skip)]
    pub cancel: Option<CancelToken> = None,
}

impl Evaluation<'_> {
    pub(super) fn variables(&self) -> &ShapeVars<f32> {
        static EMPTY: ShapeVars<f32> = ShapeVars::new();
        self.vars.unwrap_or(&EMPTY)
    }

    pub(super) fn poll(&self) -> Result<(), ImplicitError> { self.cancel.as_ref().is_none_or(|token| !token.is_cancelled()).ok_or(ImplicitError::Cancelled) }

    pub(super) fn batches<P, S, W>(
        &self,
        workers: &mut Vec<W>,
        points: &[P],
        output: &mut [S],
        batch: impl Fn(&mut W, usize, &[P], &mut [S]) -> Result<(), ImplicitError> + Sync,
    ) -> Result<(), ImplicitError>
    where
        P: Sync,
        S: Send,
        W: Default + Send,
    {
        let size = self.batch.get();
        let span = points.len().div_ceil(self.threads.map_or(1, ThreadPool::thread_count)).next_multiple_of(size);
        let segments = points.len().div_ceil(span);
        workers.resize_with(workers.len().max(segments), W::default);

        let run = |worker: &mut W, start, segment: &[P], samples: &mut [S]| {
            iter::zip(segment.chunks(size), samples.chunks_mut(size)).enumerate().try_for_each(|(chunk, (coordinates, results))| {
                self.poll()?;
                batch(worker, start + chunk * size, coordinates, results)
            })
        };
        match self.threads {
            None => run(&mut workers[0], 0, points, output),
            Some(pool) => pool.run(|| {
                workers[..segments]
                    .par_iter_mut()
                    .zip_eq(points.par_chunks(span))
                    .zip_eq(output.par_chunks_mut(span))
                    .enumerate()
                    .find_map_first(|(unit, ((worker, segment), samples))| run(worker, unit * span, segment, samples).err())
                    .map_or(Ok(()), Err)
            }),
        }
    }
}
