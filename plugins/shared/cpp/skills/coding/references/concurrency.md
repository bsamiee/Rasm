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

Execute at the boundary shell with `ex::sync_wait(ex::write_env(build_frame_plan(pool, delta), ex::prop{get_render_config, config}))`, which returns an empty optional on stop and throws on error.

Select sender adaptors by completion channel and scheduler transition:

| [INDEX] | [OPERATION]                            | [ADAPTOR]                                                |
| :-----: | :------------------------------------- | :------------------------------------------------------- |
|  [01]   | Transform value, error, or stop        | `then`, `upon_error`, `upon_stopped`                     |
|  [02]   | Continue channel with another sender   | `let_value`, `let_error`, `let_stopped`                  |
|  [03]   | Fork independent work and join results | `when_all(s1, s2, ...)`                                  |
|  [04]   | Start work on target scheduler         | `starts_on(sched, work)`                                 |
|  [05]   | Move downstream completion scheduler   | `continues_on(work, sched)`                              |
|  [06]   | Run on scheduler and return to caller  | `on(sched, work)`                                        |
|  [07]   | Parallel indices or subranges          | `bulk(par, count, fn)` or `bulk_chunked(par, count, fn)` |
|  [08]   | Convert stop into value or error       | `stopped_as_optional`, `stopped_as_error(err)`           |

- Own dynamically spawned work inside a `counting_scope`, calling `spawn(work, scope.get_token())` and joining with `scope.join()` before destruction
- Handle errors and consume values before `spawn`, as its receiver accepts only empty value and stopped completions
- Call `scope.request_stop()` to cancel associated work and `scope.close()` to stop accepting new associations before joining
- Write sequential asynchronous flows as coroutines returning `task<T, Env>`, using `co_await` for values and `co_yield with_error{err}` for failures

## [03]-[CANCELLATION]

`std::jthread` owns each thread, requesting stop and joining at destruction, and a `std::stop_callback` inside its body ends a blocking OS wait as stop arrives:

```cpp
using Read_result = std::expected<std::span<const std::byte>, std::error_code>;

auto receive_once(int socket, auto complete) -> std::jthread
    requires std::is_nothrow_invocable_v<const decltype(complete)&, Read_result>
{
    return std::jthread{[socket, complete = std::move(complete)](std::stop_token token) {
        const std::stop_callback interrupt{token, [=] { ::shutdown(socket, SHUT_RDWR); }};
        std::array<std::byte, 2'048> packet;
        const auto count = ::recv(socket, packet.data(), packet.size(), 0);
        complete(count < 0 ? Read_result{std::unexpected{std::error_code{errno, std::generic_category()}}}
                           : Read_result{std::span<const std::byte>{packet}.first(static_cast<std::size_t>(count))});
    }};
}
```

- Keep the connected stream socket open until the thread joins, and use its received span only inside the nonthrowing completion callback
- Wait through `std::condition_variable_any::wait(lock, token, ready)`, which returns the predicate's result after readiness or cancellation
- Forward an external `std::stop_token` into a worker via `std::stop_callback link{external, [&] { worker.request_stop(); }};` in caller scope

## [04]-[ATOMICS_AND_SNAPSHOTS]

Atomic calls accepting a memory order name it, and shared state publishes as whole snapshots:
- Acquire distinct mutexes together in one `std::scoped_lock` to avoid nested lock acquisition and lock-order inversion
- Publish snapshots via `immer::atom<Snapshot>`, with spinlocked loads under its default threaded policy
- Keep `update(fn)` pure, as it can repeat after a competing update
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

Rvalue `push_back` can reuse nodes no published snapshot shares.
