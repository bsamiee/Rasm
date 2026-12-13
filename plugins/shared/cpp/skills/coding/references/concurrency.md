# [CONCURRENCY]

## [01]-[CORE_AND_SHELL]

Return `{next_state, commands}` from `decide(const State&, const Event&)`. Serialize transitions, publish the new state, and release any state lock before invoking commands that can call back synchronously. Dispatch each command by type and feed completions back as events.

## [02]-[SENDERS]

Use `stdexec` to compose lazy asynchronous operations. Set schedulers explicitly where work must change execution context. Supply dependencies through receiver environments, where a query deriving `forwarding_query_t` crosses forwarding adaptors:

```cpp
namespace ex = stdexec;

inline constexpr struct Get_render_config : ex::forwarding_query_t {
    constexpr auto operator()(const auto& env) const noexcept(noexcept(env.query(*this))) -> decltype(env.query(*this)) {
        return env.query(*this);
    }
} get_render_config{};

auto build_frame_plan(ex::scheduler auto pool, const Scene_delta& delta) -> ex::sender auto {
    return ex::when_all(ex::starts_on(pool, ex::just(delta) | ex::then(tessellate_patches)),
                        ex::read_env(get_render_config) | ex::then([](const Render_config& config) { return config.lod_bias; }))
           | ex::then(select_draw_batches);
}
```

At a blocking boundary, run `ex::sync_wait(ex::write_env(build_frame_plan(pool, delta), ex::prop{get_render_config, config}))`. `sync_wait` returns an optional of the value tuple, empty on stop, and throws on error. Keep the scheduler threads needed by the sender free to run its work.

Select sender adaptors by completion channel and scheduler transition:

| [INDEX] | [OPERATION]                                          | [ADAPTOR]                                                        |
| :-----: | :--------------------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | Transform value, error, or stop                      | `then`, `upon_error`, `upon_stopped`                             |
|  [02]   | Continue channel with another sender                 | `let_value`, `let_error`, `let_stopped`                          |
|  [03]   | Fork independent work and join results               | `when_all(s1, s2, ...)`                                          |
|  [04]   | Start work on target scheduler                       | `starts_on(sched, work)`                                         |
|  [05]   | Move downstream completion scheduler                 | `continues_on(work, sched)`                                      |
|  [06]   | Run on a scheduler and resume on the start scheduler | `on(sched, work)`                                                |
|  [07]   | Parallel indices or subranges                        | `bulk(ex::par, count, fn)` or `bulk_chunked(ex::par, count, fn)` |
|  [08]   | Convert stop into value or error                     | `stopped_as_optional`, `stopped_as_error(err)`                   |

- Submit with `exec::async_scope::spawn`, request cancellation with `request_stop()`, and await `on_empty()` after producers finish
- With `std::execution::counting_scope`, submit via `std::execution::spawn(work, scope.get_token())` and signal active work with `request_stop()`
- Call `close()` to refuse new associations, then await `join()` before destroying the scope
- Handle errors and consume values before discarding a completion. Use `exec::async_scope::spawn_future` to observe it later
- `exec::task<T>` sends exceptions as `std::exception_ptr`. In `std::execution::task<T, Env>`, `co_yield std::execution::with_error{err}` sends `err`

## [03]-[CANCELLATION]

`std::jthread` requests stop and joins at destruction. A `std::stop_callback` can interrupt a blocking OS operation when the resource supports interruption:

```cpp
auto receive_once(int socket, auto complete) -> std::jthread
    requires std::is_nothrow_invocable_v<const decltype(complete)&, std::expected<std::span<const std::byte>, std::error_code>>
{
    return std::jthread{[socket, complete = std::move(complete)](std::stop_token token) {
        const std::stop_callback interrupt{token, [socket] noexcept { ::shutdown(socket, SHUT_RD); }};
        std::array<std::byte, 2'048> buffer;
        const auto count = ::recv(socket, buffer.data(), buffer.size(), 0);
        complete(count < 0 ? std::unexpected{std::error_code{errno, std::generic_category()}}
                           : std::expected<std::span<const std::byte>, std::error_code>{std::span<const std::byte>{buffer}.first(static_cast<std::size_t>(count))});
    }};
}
```

- Give the worker exclusive use of the connected stream's receive side. Cancellation targets its descriptor, so keep it open through join
- Zero bytes indicate end of stream, including local shutdown. Copy any received bytes needed after the callback
- Wait through `std::condition_variable_any::wait(lock, token, ready)`, which returns the predicate's result after readiness or cancellation
- Declare `std::stop_callback link{external, [&] { worker.request_stop(); }};` after the worker to unregister it before destroying the worker

## [04]-[ATOMICS_AND_SNAPSHOTS]

Publish shared state as whole snapshots:
- Acquire distinct mutexes together in one `std::scoped_lock` to avoid nested lock acquisition and lock-order inversion
- Publish snapshots via `immer::atom<Snapshot>`, with spinlocked loads under its default threaded policy
- Keep `update(fn)` pure, as it can repeat after a competing update
- Reclaim read-mostly lock-free nodes through `<rcu>` (`std::rcu_obj_base`, `std::rcu_domain`) or `<hazard_pointer>` (`std::hazard_pointer_obj_base`)
- Publish writes with a release. Observe them through an acquire that reads from the release or its release sequence
- Use `relaxed` for independent counts and `acq_rel` for updates that consume and publish state. A failed compare-exchange takes a load order
- Pair `std::atomic<T>::wait` with `notify_one` or `notify_all`
- Wait on a generation counter when a value can change and return to its old value before a waiter observes it

```cpp
struct Scene_snapshot {
    immer::vector<Mesh_id> visible{};
    std::uint64_t revision{};
};

auto publish_visible(immer::atom<Scene_snapshot>& state, std::span<const Mesh_id> added) -> void {
    state.update([=](Scene_snapshot current) {
        return Scene_snapshot{
            .visible = std::ranges::fold_left(
                added, std::move(current.visible), [](auto visible, Mesh_id id) static { return std::move(visible).push_back(id); }),
            .revision = current.revision + 1U,
        };
    });
}
```

Rvalue `push_back` can reuse nodes no published snapshot shares.
