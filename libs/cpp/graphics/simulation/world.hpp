#pragma once

#include <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"
#include "world.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_library {
    std::shared_ptr<graphics::scheduling::Queue> queue;
};

namespace graphics::simulation {

// --- [STORAGE]

struct Lease {
    std::size_t bytes{};
};

class Pool {
public:
    explicit Pool(scheduling::Memory memory)
        : memory_{memory} {}

    Pool(Pool&&) = delete;

    auto resource(const scheduling_resource& content, const scheduling::Shape& shape, const std::shared_ptr<Lease>& lease) -> std::expected<id<MTLResource>, scheduling::Failure>;
    auto trim(std::uint64_t rest) -> void;

    auto lease(id<MTLAllocation> named) const -> std::optional<std::weak_ptr<const Lease>>;

private:
    struct Kind {
        std::array<std::size_t, 5> extent{};
        MTLPixelFormat format{MTLPixelFormatInvalid};
        MTLTextureUsage usage{MTLTextureUsageUnknown};
        std::optional<MTLTextureType> type{};

        auto operator<=>(const Kind&) const = default;
    };

    struct Entry {
        id<MTLResource> resource;
        std::weak_ptr<const Lease> lease{};
        std::uint64_t turn{};
    };

    scheduling::Memory memory_;
    mutable std::mutex access_{};
    std::map<Kind, std::vector<Entry>> entries_{};
    std::uint64_t turn_{};
};

struct Results {
    scheduling::Stream frames{};
    std::vector<scheduling::Bound> made{};
    std::shared_ptr<const Lease> lease{};

    template <typename Held = id<MTLTexture>>
    auto at(std::uint32_t role) const -> Held {
        const auto kept = frames.resource(role);
        return static_cast<Held>(kept != nil || role >= made.size() ? kept : made[role].resource);
    }
};

// --- [TIME]

struct Moment {
    std::int64_t frame;
    double interval;

    auto start() const -> double { return (static_cast<double>(frame) - 1.0) * interval; }

    auto end() const -> double { return static_cast<double>(frame) * interval; }
};

// --- [SOLVERS]

template <typename Solver>
class Track;

struct Step {
    const scheduling::Queue& queue;
    scheduling::Schedule& schedule;
    Pool& pool;
    std::vector<std::shared_ptr<const void>>& retained;
    Moment moment;
    std::uint64_t order;
    bool begins{};
    std::size_t bytes{};

    auto run(scheduling::Operation operation, scheduling::Stream frames = {}) -> std::expected<Results, scheduling::Failure>;

    template <typename Solver>
    auto state(const Track<Solver>& followed [[clang::lifetimebound]]) const -> std::optional<const typename Solver::State&> {
        return followed.running(followed.order() < order ? moment.frame : moment.frame - 1);
    }
};

class Member;

struct Named {
    id<MTLAllocation> _Nullable allocation;
    std::string_view member;
    std::shared_ptr<const Lease> lease{};
};

struct Needs {
    std::vector<std::shared_ptr<const Member>> followed{};
    std::vector<Named> named{};
    bool passing{};
    std::optional<std::int64_t> memory{};
};

struct Present {
    std::int64_t standing;
    std::int64_t first;
    std::int64_t last;

    auto earliest() const -> std::int64_t { return std::min(standing, first); }

    auto free(std::int64_t frame) const -> bool { return frame == standing || frame == first || frame == last; }

    auto needs(std::int64_t frame) const -> bool { return frame == standing || (first <= frame && frame <= last); }
};

struct Start {
    std::int64_t frame;
    std::int64_t settled;

    auto operator==(const Start&) const -> bool = default;
};

class Member {
public:
    virtual ~Member();

    Member(Member&&) = delete;

    auto order() const -> std::uint64_t { return order_; }

    auto made() const -> std::int64_t { return made_; }

    auto latest() const -> std::int64_t { return states_.empty() ? made_ : states_.rbegin()->first; }

    auto start(std::int64_t needed) const -> Start;
    auto solvable(std::int64_t first, std::int64_t last) const -> bool;
    auto lost() const -> std::optional<std::int64_t>;
    auto followed(std::int64_t first) const -> std::vector<std::shared_ptr<const Member>>;
    auto state(std::int64_t frame) const -> std::shared_ptr<const void>;

    auto first_whole(std::int64_t least, std::predicate<std::int64_t> auto whole) const -> std::optional<std::int64_t> {
        const auto found = std::ranges::find_if(states_.lower_bound(least), states_.end(), whole, [](const auto& entry) static { return entry.first; });
        return found != states_.end() ? std::optional{found->first} : std::nullopt;
    }

    auto reach(Step& step, std::optional<std::int64_t> opening) -> std::expected<void, scheduling::Failure>;
    auto keep() -> std::expected<void, scheduling::Failure>;
    auto cut(std::int64_t first) -> void;
    auto retire() -> void;

    auto weight(const Present& present) const -> std::size_t;
    auto thin(std::int64_t spacing, const Present& present) -> void;

    auto named() const -> std::size_t { return brought_ - scenes_.rbegin()->second.bytes; }

    auto oldest(std::int64_t present) const -> std::optional<std::int64_t>;
    auto forget() -> void;

protected:
    struct Scene_entry {
        std::shared_ptr<const void> held;
        std::shared_ptr<const Needs> needs;
        std::size_t bytes;
    };

    struct State_entry {
        std::shared_ptr<const void> held;
        std::size_t bytes;
    };

    Member(std::uint64_t order, Scene_entry first)
        : order_{order}, first_{std::move(first)} {}

    auto join(std::int64_t frame) -> void;
    auto opens(std::int64_t standing, std::int64_t target) const -> std::int64_t;
    auto change(std::int64_t frame, Scene_entry next) -> void;

    auto current(std::int64_t frame) const -> const void* _Nullable { return running_ && running_->first == frame && frame >= settled_ ? running_->second.held.get() : nullptr; }

private:
    virtual auto solved(Step& step, const void* scene, const void* _Nullable before) const -> std::expected<State_entry, scheduling::Failure> = 0;
    virtual auto checked(const void* state) const -> std::expected<void, scheduling::Failure> = 0;
    virtual auto joined(const Scene_entry& held, const Scene_entry& next) const -> Scene_entry = 0;

    auto scene_at(std::int64_t frame) const -> std::optional<const Scene_entry&>;

    std::uint64_t order_;
    bool forgotten_{};
    Scene_entry first_;
    std::int64_t made_{};
    std::int64_t spent_{};
    std::int64_t settled_{};
    std::size_t brought_{};
    std::optional<std::pair<std::int64_t, State_entry>> running_{};
    std::map<std::int64_t, Scene_entry> scenes_{};
    std::map<std::int64_t, State_entry> states_{};
};

template <typename Solver>
concept Solves = requires(const Solver& solver, Step& step, const typename Solver::Scene& scene, const typename Solver::State& before) {
    { solver.stepped(step, scene, before) } -> std::same_as<std::expected<typename Solver::State, scheduling::Failure>>;
    { scene.needs } -> std::convertible_to<const Needs&>;
};

template <Solves Solver>
auto began(const Solver&, Step&, const typename Solver::Scene&) -> std::expected<typename Solver::State, scheduling::Failure> {
    return {};
}

template <Solves Solver>
    requires requires(const Solver& solver, Step& step, const typename Solver::Scene& scene) { solver.blank(step, scene); }
auto began(const Solver& solver, Step& step, const typename Solver::Scene& scene) -> std::expected<typename Solver::State, scheduling::Failure> {
    return solver.blank(step, scene);
}

template <Solves Solver>
auto proven(const Solver&, const typename Solver::State&) -> std::expected<void, scheduling::Failure> {
    return {};
}

template <Solves Solver>
    requires requires(const Solver& solver, const typename Solver::State& state) { solver.checked(state); }
auto proven(const Solver& solver, const typename Solver::State& state) -> std::expected<void, scheduling::Failure> {
    return solver.checked(state);
}

template <Solves Solver>
auto merged(const Solver&, const typename Solver::Scene&, const typename Solver::Scene& next) -> typename Solver::Scene {
    return next;
}

template <Solves Solver>
    requires requires(const Solver& solver, const typename Solver::Scene& scene) { solver.joined(scene, scene); }
auto merged(const Solver& solver, const typename Solver::Scene& held, const typename Solver::Scene& next) -> typename Solver::Scene {
    return solver.joined(held, next);
}

template <typename Solver>
class Track final : public Member {
public:
    Track(std::uint64_t order, Solver solver, typename Solver::Scene first)
        : Member{order, stored(std::move(first))}, solver_{std::move(solver)} {}

    auto solver() const -> const Solver& { return solver_; }

    auto running(std::int64_t frame) const -> std::optional<const typename Solver::State&> {
        const auto* const found = static_cast<const typename Solver::State*>(current(frame));
        return found != nullptr ? std::optional<const typename Solver::State&>{*found} : std::nullopt;
    }

private:
    friend class World;

    static auto stored(typename Solver::Scene scene) -> Scene_entry {
        const auto held = std::make_shared<const typename Solver::Scene>(std::move(scene));
        const std::shared_ptr<const Needs> needs{held, &held->needs};
        return {.held = held, .needs = needs, .bytes = sizeof(typename Solver::Scene)};
    }

    static auto scene_of(const void* held) -> const typename Solver::Scene& { return *static_cast<const typename Solver::Scene*>(held); }

    static auto state_of(const void* held) -> const typename Solver::State& { return *static_cast<const typename Solver::State*>(held); }

    auto solved(Step& step, const void* scene, const void* _Nullable before) const -> std::expected<State_entry, scheduling::Failure> override {
        return (before != nullptr ? solver_.stepped(step, scene_of(scene), state_of(before)) : began(solver_, step, scene_of(scene))).transform([&](typename Solver::State state) {
            return State_entry{.held = std::make_shared<const typename Solver::State>(std::move(state)), .bytes = step.bytes};
        });
    }

    auto checked(const void* state) const -> std::expected<void, scheduling::Failure> override { return proven(solver_, state_of(state)); }

    auto joined(const Scene_entry& held, const Scene_entry& next) const -> Scene_entry override { return stored(merged(solver_, scene_of(held.held.get()), scene_of(next.held.get()))); }

    Solver solver_;
};

// --- [WORLDS]

struct Frame {
    std::shared_ptr<const simulation_clock> clock;
    std::int64_t number;
    std::map<std::uint64_t, std::shared_ptr<const void>> states;

    auto time() const -> double { return static_cast<double>(number) * clock->frame; }
};

class World {
public:
    World(const simulation_library& library, simulation_clock clock)
        : queue_{library.queue}, clock_{std::make_shared<const simulation_clock>(clock)}, pool_{queue_->memory()} {}

    World(World&&) = delete;

    ~World() {
        std::ranges::for_each(members_, [](const std::shared_ptr<Member>& member) static { member->retire(); });
    }

    auto clock() const -> const std::shared_ptr<const simulation_clock>& { return clock_; }

    template <Solves Solver, typename Stated>
    auto scene(const Solver& solver, const Stated& stated) const -> std::expected<typename Solver::Scene, scheduling::Failure> {
        return solver.scene(stated, clock_->frame).and_then([this](typename Solver::Scene made) { return lease(made.needs).transform([&made] { return std::move(made); }); });
    }

    template <Solves Solver>
    auto make(Solver solver, typename Solver::Scene scene) -> std::shared_ptr<Track<Solver>> {
        const std::unique_lock held{access_};
        auto track = std::make_shared<Track<Solver>>(orders_++, std::move(solver), std::move(scene));
        pending_.push_back([this, track](std::int64_t) {
            track->join(standing_);
            members_.push_back(track);
        });
        return track;
    }

    template <Solves Solver>
    auto edit(const std::shared_ptr<Track<Solver>>& track, typename Solver::Scene scene) -> void {
        const std::unique_lock held{access_};
        pending_.push_back([this, track, next = Track<Solver>::stored(std::move(scene))](std::int64_t target) {
            const auto frame = track->opens(standing_, target);
            changed(track->order(), frame);
            track->change(frame, next);
        });
    }

    auto release(std::uint64_t order) -> void;

    auto advance(double time, scheduling_pace pace, const std::uint32_t* _Nullable cancelled, double* _Nullable share) -> std::expected<void, scheduling::Failure>;
    auto earliest() const -> double;
    auto frame() const -> std::shared_ptr<const Frame>;

private:
    struct Run {
        std::shared_ptr<Member> member;
        Start start;
    };

    auto lease(Needs& needs) const -> std::expected<void, scheduling::Failure>;
    auto absorb(std::int64_t target) -> void;
    auto changed(std::uint64_t order, std::int64_t frame) -> void;
    auto prune() -> void;
    auto runs(std::int64_t target) const -> std::vector<Run>;
    auto horizon() const -> std::int64_t;
    auto solved(scheduling::Schedule& schedule, std::span<const Run> runs, std::int64_t target, double* _Nullable share) -> std::expected<void, scheduling::Failure>;
    auto settle(const Present& present) -> void;
    auto publish() -> void;

    std::shared_ptr<scheduling::Queue> queue_;
    std::shared_ptr<const simulation_clock> clock_;
    Pool pool_;
    std::int64_t standing_{};
    std::vector<std::shared_ptr<Member>> members_{};
    std::mutex solving_{};
    mutable std::mutex access_{};
    std::uint64_t orders_{};
    std::vector<std::function<void(std::int64_t)>> pending_{};
    std::set<std::uint64_t> released_{};
    std::shared_ptr<const Frame> published_{};
    double earliest_{};
};

}

struct simulation_frame {
    std::shared_ptr<const graphics::simulation::Frame> held;
};

struct simulation_world {
    std::shared_ptr<graphics::simulation::World> held;
};

namespace graphics::simulation {

template <typename Solver>
struct Handle {
    std::shared_ptr<World> world;
    std::shared_ptr<Track<Solver>> track;

    Handle(std::shared_ptr<World> home, Solver solver, typename Solver::Scene scene)
        : world{std::move(home)}, track{world->make(std::move(solver), std::move(scene))} {}

    Handle(Handle&&) = delete;

    ~Handle() { world->release(track->order()); }

    template <typename Stated>
    auto edit(const Stated& stated) const -> std::expected<void, scheduling::Failure> {
        return world->scene(track->solver(), stated).transform([this](typename Solver::Scene next) { world->edit(track, std::move(next)); });
    }

    auto state(const simulation_frame& frame) const -> std::expected<std::reference_wrapper<const typename Solver::State>, scheduling::Failure> {
        const auto& [clock, _, states] = *frame.held;
        const auto found = clock == world->clock() ? states.find(track->order()) : states.end();
        return found != states.end() ? std::expected<std::reference_wrapper<const typename Solver::State>, scheduling::Failure>{*static_cast<const typename Solver::State*>(found->second.get())}
                                     : scheduling::failure(scheduling::Cause::missing, "the frame lies before the solver began, or belongs to another world");
    }

    template <typename Field>
    auto read(const simulation_frame& frame, auto quantity, Field& field) const -> std::expected<void, scheduling::Failure> {
        return state(frame).and_then([&](const typename Solver::State& held) { return track->solver().field(held, quantity, frame.held->time()); }).transform([&](Field made) {
            made.picture.slot = field.picture.slot;
            field = made;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLANS]

auto request_of(std::span<const scheduling::Bound> resources, std::uint64_t wanted) -> scheduling_request;

template <auto Plan, typename Record>
    requires std::invocable<decltype(Plan), const Record*, const scheduling_request*, void*, std::size_t, scheduling_refusal*>
auto operation_of(const Record& record [[clang::lifetimebound]], std::span<scheduling::Bound> resources = {}, std::uint64_t wanted = 0U) -> scheduling::Operation {
    return {.planner = scheduling::planner_of<Plan>, .record = &record, .request = request_of(resources, wanted), .resources = resources};
}

constexpr auto roles(std::convertible_to<std::uint32_t> auto... role) -> std::uint64_t { return ((std::uint64_t{1} << static_cast<std::uint32_t>(role)) | ...); }

auto accepted(const scheduling::Operation& operation) -> std::expected<std::optional<std::int64_t>, scheduling::Failure>;

// --- [SOLVERS]

template <typename Held, typename Stated, typename... Given>
auto created(const simulation_world& world, const Stated& stated, Held* _Nullable* _Nonnull made, const Given&... given) -> std::expected<void, scheduling::Failure> {
    return [&]<typename Solver>(std::type_identity<Handle<Solver>>) {
        Solver solver{given...};
        return world.held->scene(solver, stated).transform([&](typename Solver::Scene first) { *made = new Held{.held = {world.held, std::move(solver), std::move(first)}}; });
    }(std::type_identity<decltype(Held::held)>{});
}

}

#pragma clang assume_nonnull end
