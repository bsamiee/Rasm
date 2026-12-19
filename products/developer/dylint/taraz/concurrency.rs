// --- [COMPOSITION] ---------------------------------------------------------------------

mod blocking_call_in_async;
mod detached_task;
mod effect_in_rcu;
mod short_circuited_join;
mod unending_join;

rules! { Passes; blocking_call_in_async, detached_task, effect_in_rcu, short_circuited_join, unending_join }
