# [CONCURRENCY]

Structured concurrency separates pure decision cores from asynchronous execution shells, representing effects as command data or composable senders and propagating cancellation and dependencies explicitly.

## [01]-[CORE_AND_SHELL]

Keep domain transitions pure by returning effect commands as a closed `std::variant`, letting the boundary shell execute each command against its runtime clients:
- Signature shape: `decide(const State&, const Event&) -> Transition` returning `{next_state, commands}`
- Shell runs one exhaustive `command.visit(Overloaded{...})` per command, feeding completion events back into `decide`
- Pure cores remain deterministic, lock-free, and testable without clocks, sockets, or thread pools

## [02]-[SENDERS]

Use `stdexec` (`std::execution` sender/receiver model) to describe asynchronous graphs as composable values executed lazily on an explicit scheduler. Dependencies enter through receiver environments via `forwarding_query` tags in place of threading context pointers through every call:

```cpp
namespace ex = stdexec;

inline constexpr struct Get_render_config_t : ex::forwarding_query_t {
    constexpr auto operator()(const auto& env) const noexcept(noexcept(env.query(*this))) -> decltype(env.query(*this)) {
        return env.query(*this);
    }
} get_render_config{};

auto build_frame_plan(ex::scheduler auto pool, const Scene_delta& delta) -> ex::sender auto {
    auto geometry = ex::starts_on(pool, ex::just(delta) | ex::then(tessellate_patches));
    auto quality = ex::read_env(get_render_config) | ex::then(&Render_config::lod_bias);
    return ex::when_all(std::move(geometry), std::move(quality)) | ex::then(select_draw_batches);
}
```

Execute at the boundary shell with `ex::sync_wait(ex::write_env(build_frame_plan(pool, delta), ex::prop{get_render_config, config}))`.

Select sender adaptors by completion channel and scheduler transition:

| [INDEX] | [OPERATION]                            | [ADAPTOR]                                                |
| :-----: | :------------------------------------- | :------------------------------------------------------- |
|  [01]   | Transform value, error, or stop        | `then`, `upon_error`, `upon_stopped`                     |
|  [02]   | Continue channel with another sender   | `let_value`, `let_error`, `let_stopped`                  |
|  [03]   | Fork independent work and join results | `when_all(s1, s2, ...)`                                  |
|  [04]   | Start work on target scheduler         | `starts_on(sched, work)`                                 |
|  [05]   | Move downstream completion scheduler   | `continues_on(work, sched)`                              |
|  [06]   | Run on scheduler and return to caller  | `on(sched, work)`                                        |
|  [07]   | Parallel indexed execution             | `bulk(par, count, fn)` or `bulk_chunked(par, count, fn)` |
|  [08]   | Convert stop into value or error       | `stopped_as_optional`, `stopped_as_error(err)`           |

- Own dynamically spawned work inside a `counting_scope`, calling `spawn(work, scope.get_token())` and joining with `scope.join()` before destruction
- Handle errors before `spawn`, as scope tokens refuse senders that can complete with unhandled errors
- Write sequential asynchronous flows as coroutines returning `task<T, Env>`, using `co_await` for values and `co_yield with_error{err}` for failures
- Derive only forwarding queries (`ex::forwarding_query_t`) for environment values that must cross adaptor boundaries

## [03]-[CANCELLATION]

Threads are owned by `std::jthread` so destruction requests stop and joins automatically, never detached or left running past owner lifetime:

```cpp
auto run_poller(std::chrono::milliseconds cadence, std::invocable auto on_tick) -> std::jthread {
    return std::jthread{[cadence, on_tick = std::move(on_tick)](std::stop_token token) {
        std::mutex gate;
        std::condition_variable_any signal;
        auto lock = std::unique_lock{gate};
        const auto stopped = [&] { return token.stop_requested(); };
        for (bool done = stopped(); !done; done = signal.wait_for(lock, token, cadence, stopped)) {
            std::invoke(on_tick);
        }
    }};
}
```

- Replace `std::thread`, `.detach()`, `std::async`, and blind `sleep_for` with `std::jthread` and stop-aware `std::condition_variable_any` waits
- Forward an external `std::stop_token` into a worker via `std::stop_callback link{external, [&] { worker.request_stop(); }};` in caller scope
- Register `std::stop_callback` inside the operation scope to cancel blocking OS waits (sockets, descriptors, host handles) immediately on stop

## [04]-[ATOMICS_AND_SNAPSHOTS]

Every atomic call names its `std::memory_order` explicitly through `.load(order)`, `.store(value, order)`, `.fetch_add(delta, order)`, or `.compare_exchange_weak(expected, desired, success, failure)`, omitting overloaded operators and implicit sequential consistency:

| [INDEX] | [USE]                                       | [MEMORY_ORDER]               |
| :-----: | :------------------------------------------ | :--------------------------- |
|  [01]   | Independent counter with no data dependency | `std::memory_order::relaxed` |
|  [02]   | Publish written data to another thread      | `std::memory_order::release` |
|  [03]   | Observe published data from another thread  | `std::memory_order::acquire` |
|  [04]   | Read-modify-write publishing and observing  | `std::memory_order::acq_rel` |
|  [05]   | Global total order across distinct atomics  | `std::memory_order::seq_cst` |

- Hold at most one mutex per locked call; acquire distinct mutexes together in one `std::scoped_lock` to eliminate lock-order inversion
- Publish wait-free immutable snapshots via `immer::atom<Snapshot>` (batching structural edits through `.transient()` and `.persistent()`)
- Reclaim read-mostly lock-free nodes through `<rcu>` (`std::rcu_obj_base`, `std::rcu_domain`) or `<hazard_pointer>` (`std::hazard_pointer_obj_base`)
- Use `std::atomic<T>::wait` and `notify_one` / `notify_all` for low-contention state transitions in place of spin loops

```cpp
struct Scene_snapshot {
    immer::vector<Mesh_id> visible{};
    std::uint64_t revision{};
};

auto publish_visible(immer::atom<Scene_snapshot>& state, std::span<const Mesh_id> added) -> void {
    state.update([added](Scene_snapshot current) {
        auto draft = std::ranges::fold_left(added, current.visible.transient(), [](auto acc, Mesh_id id) static {
            return acc.push_back(id), std::move(acc);
        });
        return Scene_snapshot{.visible = draft.persistent(), .revision = current.revision + 1u};
    });
}
```
