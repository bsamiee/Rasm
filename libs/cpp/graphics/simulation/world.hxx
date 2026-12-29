#pragma once

#import <Metal/Metal.h>
#include <objc/objc.h>

#include <algorithm>
#include <array>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <list>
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

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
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
    explicit Pool(scheduling::Memory memory);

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
    std::map<Kind, std::list<Entry>> entries_{};
    std::uint64_t turn_{};
    scheduling::Memory::Registration registration_;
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

    Step(const scheduling::Queue& device, scheduling::Schedule& submission, Pool& memory, std::vector<std::shared_ptr<const void>>& kept, Moment at, std::uint64_t index)
        : queue{device}, schedule{submission}, pool{memory}, retained{kept}, moment{at}, order{index} {}

    Step(Step&&) = delete("a solver borrows this step until its commands are recorded");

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

    auto keeps(std::int64_t frame, std::int64_t spacing) const -> bool { return frame == standing || (first <= frame && frame <= last) || (spacing != 0 && frame % spacing == 0); }
};

struct Start {
    std::int64_t frame;
    std::int64_t settled;

    auto operator==(const Start&) const -> bool = default;
};

class Member {
    friend class World;

public:
    virtual ~Member();

    Member(Member&&) = delete;

    auto order() const -> std::uint64_t { return order_; }

    auto made() const -> std::int64_t { return made_; }

    auto latest() const -> std::int64_t { return states_.empty() ? made_ : states_.rbegin()->first; }

    auto start(std::int64_t needed) const -> Start;
    auto solvable(std::int64_t first, std::int64_t last) const -> bool;
    auto lost() const -> std::optional<std::int64_t>;

    auto followed(std::int64_t first) const [[clang::lifetimebound]] {
        return std::ranges::subrange(scene_from(first), scenes_.end()) | std::views::transform([](const auto& entry) static -> const auto& { return entry.second.needs->followed; }) | std::views::join;
    }

    auto state(std::int64_t frame) const -> std::shared_ptr<const void>;

    auto first_whole(std::int64_t least, std::predicate<std::int64_t> auto whole) const -> std::optional<std::int64_t> {
        const auto found = std::ranges::find_if(states_.lower_bound(least), states_.end(), whole, [](const auto& entry) static { return entry.first; });
        return found != states_.end() ? std::optional{found->first} : std::nullopt;
    }

    auto reach(Step& step, std::optional<std::int64_t> opening) -> std::expected<void, scheduling::Failure>;
    auto keep() -> std::expected<void, scheduling::Failure>;
    auto cut(std::int64_t first) -> void;
    auto retire() -> void;

    auto weight(std::int64_t spacing, const Present& present) const -> std::size_t;
    auto thin(std::int64_t spacing, const Present& present) -> void;

    auto named() const -> std::size_t { return brought_ - scenes_.rbegin()->second.bytes; }

    auto oldest(std::int64_t present) const -> std::optional<std::int64_t>;
    auto forget() -> std::size_t;

protected:
    struct Scene_entry {
        std::shared_ptr<const void> held;
        const Needs* needs;
        std::size_t bytes;
    };

    struct State_entry {
        std::shared_ptr<const void> held;
        std::size_t bytes;
    };

    Member(std::uint64_t order, std::shared_ptr<const simulation_clock> clock)
        : order_{order}, clock_{std::move(clock)} {}

    auto join(std::int64_t frame, Scene_entry first) -> void;
    auto opens(std::int64_t standing, std::int64_t target) const -> std::int64_t;
    auto change(std::int64_t frame, Scene_entry next) -> void;

    auto current(std::int64_t frame) const -> std::optional<const std::shared_ptr<const void>&> {
        const auto& held = running_.state.held;
        return held != nullptr && running_.frame == frame && frame >= settled_ ? std::optional<const std::shared_ptr<const void>&>{held} : std::nullopt;
    }

private:
    struct Running {
        std::int64_t frame{};
        State_entry state{};
    };

    virtual auto solved(Step& step, const Scene_entry& scene, const std::shared_ptr<const void>& before) const -> std::expected<State_entry, scheduling::Failure> = 0;
    virtual auto checked(const std::shared_ptr<const void>& state) const -> std::expected<void, scheduling::Failure> = 0;
    virtual auto joined(const Scene_entry& held, const Scene_entry& next) const -> Scene_entry = 0;

    auto scene_from(std::int64_t frame) const -> std::map<std::int64_t, Scene_entry>::const_iterator {
        const auto next = scenes_.upper_bound(frame);
        return next == scenes_.begin() ? next : std::prev(next);
    }

    auto scene_at(std::int64_t frame) const -> const Scene_entry& { return scene_from(frame)->second; }

    auto forgot(std::int64_t frame) const -> bool { return forgotten_ && frame < scenes_.begin()->first; }

    std::uint64_t order_;
    std::shared_ptr<const simulation_clock> clock_;
    bool forgotten_{};
    std::int64_t made_{};
    std::int64_t spent_{};
    std::int64_t settled_{};
    std::size_t brought_{};
    Running running_{};
    std::map<std::int64_t, Scene_entry> scenes_{};
    std::map<std::int64_t, State_entry> states_{};
};

template <typename Solver>
concept Solves = requires(const Solver& solver, Step& step, const Solver::Scene& scene, const Solver::State& before) {
    { solver.stepped(step, scene, before) } -> std::same_as<std::expected<typename Solver::State, scheduling::Failure>>;
    { scene.needs } -> std::convertible_to<const Needs&>;
};

template <Solves Solver>
auto began(const Solver&, Step&, const typename Solver::Scene&) -> std::expected<typename Solver::State, scheduling::Failure> {
    return {};
}

template <Solves Solver>
    requires requires(const Solver& solver, Step& step, const Solver::Scene& scene) { solver.blank(step, scene); }
auto began(const Solver& solver, Step& step, const typename Solver::Scene& scene) -> std::expected<typename Solver::State, scheduling::Failure> {
    return solver.blank(step, scene);
}

template <typename State>
auto proven(const State&) -> std::expected<void, scheduling::Failure> {
    return {};
}

template <typename State>
    requires requires(const State& state) { state.checked(); }
auto proven(const State& state) -> std::expected<void, scheduling::Failure> {
    return state.checked();
}

template <typename Solver>
class Track final : public Member {
public:
    Track(std::uint64_t order, std::shared_ptr<const simulation_clock> clock, Solver solver)
        : Member{order, std::move(clock)}, solver_{std::move(solver)} {}

    auto solver() const -> const Solver& { return solver_; }

    auto running(std::int64_t frame) const -> std::optional<const typename Solver::State&> { return current(frame).transform(state_of); }

private:
    friend class World;

    static auto stored(Solver::Scene scene) -> Scene_entry {
        const auto held = std::make_shared<const typename Solver::Scene>(std::move(scene));
        return {.held = held, .needs = &held->needs, .bytes = sizeof(typename Solver::Scene)};
    }

    static auto scene_of(const Scene_entry& entry) -> const Solver::Scene& { return *static_cast<const Solver::Scene*>(entry.held.get()); }

    static auto state_of(const std::shared_ptr<const void>& held) -> const Solver::State& { return *static_cast<const Solver::State*>(held.get()); }

    auto solved(Step& step, const Scene_entry& scene, const std::shared_ptr<const void>& before) const -> std::expected<State_entry, scheduling::Failure> override {
        return (before != nullptr ? solver_.stepped(step, scene_of(scene), state_of(before)) : began(solver_, step, scene_of(scene))).transform([&](Solver::State state) {
            return State_entry{.held = std::make_shared<const typename Solver::State>(std::move(state)), .bytes = step.bytes};
        });
    }

    auto checked(const std::shared_ptr<const void>& state) const -> std::expected<void, scheduling::Failure> override { return proven(state_of(state)); }

    static auto merged(const Scene_entry&, const Scene_entry& next) -> Scene_entry { return next; }

    static auto merged(const Scene_entry& held, const Scene_entry& next) -> Scene_entry
        requires requires(const Solver::Scene& scene) { scene.joined(scene); }
    {
        return stored(scene_of(held).joined(scene_of(next)));
    }

    auto joined(const Scene_entry& held, const Scene_entry& next) const -> Scene_entry override { return merged(held, next); }

    Solver solver_;
};

// --- [WORLDS]

struct Frame {
    std::shared_ptr<const simulation_clock> clock;
    double seconds;
    std::map<std::uint64_t, std::shared_ptr<const void>> states;
};

class World {
public:
    World(const simulation_library& library, simulation_clock clock)
        : queue_{library.queue}, clock_{std::make_shared<const simulation_clock>(clock)}, pool_{queue_->memory()} {}

    World(World&&) = delete;

    ~World() { std::ranges::for_each(members_, &Member::retire); }

    auto queue() const [[clang::lifetimebound]] -> const scheduling::Queue& { return *queue_; }

    auto clock() const -> const std::shared_ptr<const simulation_clock>& { return clock_; }

    template <Solves Solver, typename Stated>
    auto scene(const Solver& solver, const Stated& stated) const -> std::expected<typename Solver::Scene, scheduling::Failure> {
        return solver.scene(stated, clock_->frame).and_then([this](Solver::Scene made) { return lease(made.needs).transform([&made] { return std::move(made); }); });
    }

    template <Solves Solver>
    auto make(Solver solver, Solver::Scene scene) -> std::shared_ptr<Track<Solver>> {
        const std::unique_lock held{access_};
        auto track = std::make_shared<Track<Solver>>(orders_++, clock_, std::move(solver));
        pending_.push_back({.member = track, .scene = Track<Solver>::stored(std::move(scene))});
        return track;
    }

    template <Solves Solver>
    auto edit(const std::shared_ptr<Track<Solver>>& track, Solver::Scene scene) -> void {
        const std::unique_lock held{access_};
        pending_.push_back({.member = track, .scene = Track<Solver>::stored(std::move(scene))});
    }

    auto release(std::uint64_t order) -> void { prune(std::unique_lock{solving_, std::try_to_lock}, order); }

    auto advance(double time, const scheduling::Submission& asked, std::optional<double&> share) -> std::expected<void, scheduling::Failure>;
    auto earliest() const -> double;
    auto frame() const -> std::shared_ptr<const Frame>;

private:
    struct Change {
        std::shared_ptr<Member> member;
        Member::Scene_entry scene;
    };

    struct Run {
        std::shared_ptr<Member> member;
        Start start;
    };

    auto lease(Needs& needs) const -> std::expected<void, scheduling::Failure>;
    auto absorb(std::int64_t target) -> void;
    auto changed(std::uint64_t order, std::int64_t frame) -> void;
    auto prune(const std::unique_lock<std::mutex>& solving, std::optional<std::uint64_t> released = {}) -> void;
    auto runs(std::int64_t target) const -> std::vector<Run>;
    auto horizon() const -> std::int64_t;
    auto solved(scheduling::Schedule& schedule, std::span<const Run> runs, std::int64_t target, std::optional<double&> share) -> std::expected<void, scheduling::Failure>;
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
    std::vector<Change> pending_{};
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

    Handle(std::shared_ptr<World> home, Solver solver, Solver::Scene scene)
        : world{std::move(home)}, track{world->make(std::move(solver), std::move(scene))} {}

    Handle(Handle&&) = default;

    ~Handle() {
        std::ranges::for_each(data::outcomes::borrowed(world.get()), [this](World& home) { home.release(track->order()); });
    }

    template <typename Stated>
    auto edit(const Stated& stated) const -> std::expected<void, scheduling::Failure> {
        return world->scene(track->solver(), stated).transform([this](Solver::Scene next) { world->edit(track, std::move(next)); });
    }

    auto state(const simulation_frame& frame) const -> std::expected<std::reference_wrapper<const typename Solver::State>, scheduling::Failure> {
        const auto& [clock, _, states] = *frame.held;
        const auto found = clock == world->clock() ? states.find(track->order()) : states.end();
        return found != states.end() ? std::expected<std::reference_wrapper<const typename Solver::State>, scheduling::Failure>{*static_cast<const Solver::State*>(found->second.get())}
                                     : scheduling::failure(scheduling::Cause::missing, "the frame lies before the solver began, or belongs to another world");
    }

    auto snapshot(double seconds, Solver::State value) const -> std::unique_ptr<simulation_frame> {
        Frame made{.clock = world->clock(), .seconds = seconds, .states = {{track->order(), std::make_shared<const typename Solver::State>(std::move(value))}}};
        return std::make_unique<simulation_frame>(std::make_shared<const Frame>(std::move(made)));
    }

    template <typename Field>
    auto read(const simulation_frame& frame, auto quantity, Field& field) const -> std::expected<void, scheduling::Failure> {
        return state(frame).and_then([&](const Solver::State& held) { return track->solver().field(held, quantity, frame.held->seconds); }).transform([&](Field made) {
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

auto plan_size(const scheduling::Operation& operation, std::span<std::byte> storage = {}) -> std::expected<std::size_t, scheduling::Failure>;
auto memory_of(const scheduling::Operation& operation) -> std::expected<std::optional<std::int64_t>, scheduling::Failure>;

// --- [SOLVERS]

template <typename Held, typename Stated, typename... Controls>
auto created(const simulation_world& world, const Stated& stated, Held* _Nullable* _Nonnull made, void* _Nullable* _Nullable error, const Controls&... controls) noexcept -> scheduling_status {
    return scheduling::reported(error, [&] {
        return [&]<typename Solver>(std::type_identity<Handle<Solver>>) {
            Solver solver{controls...};
            return world.held->scene(solver, stated).transform([&](Solver::Scene first) { *made = std::make_unique<Held>(Held{.held = {world.held, std::move(solver), std::move(first)}}).release(); });
        }(std::type_identity<decltype(Held::held)>{});
    });
}

}

#pragma clang assume_nonnull end
