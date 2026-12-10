# [CONCURRENCY]

Structured concurrency separates pure decision cores from asynchronous execution shells, representing effects as command data or composable senders and propagating cancellation and dependencies explicitly.

## [01]-[CORE_AND_SHELL]

Keep domain transitions pure by returning effect commands as a closed `std::variant`, letting the boundary shell execute each command against its runtime clients:
- Signature shape: `decide(const State&, const Event&) -> Transition` returning `{next_state, commands}`
- Shell runs one exhaustive `command.visit(Overloaded{...})` per command, feeding completion events back into `decide`

## [02]-[SENDERS]

Use `stdexec` (`std::execution` sender/receiver model) to describe asynchronous graphs as composable values executed lazily on an explicit scheduler. Dependencies enter through receiver environments, where a query tag deriving `forwarding_query_t` crosses adaptors:

```cpp
namespace ex = stdexec;

inline constexpr struct Get_render_config : ex::forwarding_query_t {
    constexpr auto operator()(const auto& env) const noexcept -> decltype(env.query(*this)) { return env.query(*this); }
} get_render_config{};

auto build_frame_plan(ex::scheduler auto pool, const Scene_delta& delta) -> ex::sender auto {
    return ex::when_all(ex::starts_on(pool, ex::just(delta) | ex::then(tessellate_patches)),
                        ex::read_env(get_render_config) | ex::then(&Render_config::lod_bias))
           | ex::then(select_draw_batches);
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

## [03]-[CANCELLATION]

`std::jthread` owns each thread, requesting stop and joining at destruction, and a `std::stop_callback` inside its body ends a blocking OS wait as stop arrives:

```cpp
auto serve(int socket, std::invocable<std::span<const std::byte>> auto on_packet) -> std::jthread {
    return std::jthread{[=](std::stop_token token) {
        const std::stop_callback interrupt{token, [=] { ::shutdown(socket, SHUT_RDWR); }};
        std::array<std::byte, 2'048> packet;
        const auto receive = [&](int source) { return std::span{packet}.first(std::max(::recv(source, packet.data(), packet.size(), 0), 0L)); };
        std::ranges::for_each(std::views::repeat(socket)
                                  | std::views::transform(receive)
                                  | std::views::cache_latest
                                  | std::views::take_while(std::not_fn<std::ranges::empty>()),
                              on_packet);
    }};
}
```

- Wait for shared state through `std::condition_variable_any::wait(lock, token, ready)`, which returns once stop is requested
- Forward an external `std::stop_token` into a worker via `std::stop_callback link{external, [&] { worker.request_stop(); }};` in caller scope

## [04]-[ATOMICS_AND_SNAPSHOTS]

Every atomic call names its `std::memory_order`, and shared state publishes as whole snapshots:
- Hold at most one mutex per locked call; acquire distinct mutexes together in one `std::scoped_lock` to eliminate lock-order inversion
- Publish immutable snapshots via `immer::atom<Snapshot>`, where `load()` copies a pointer under a spinlock and `update(fn)` retries on a lost race
- Reclaim read-mostly lock-free nodes through `<rcu>` (`std::rcu_obj_base`, `std::rcu_domain`) or `<hazard_pointer>` (`std::hazard_pointer_obj_base`)
- Use `std::atomic<T>::wait` and `notify_one` / `notify_all` for low-contention state transitions in place of spin loops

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

Rvalue `push_back` reuses nodes no published snapshot shares, so each update copies a shared node once.
