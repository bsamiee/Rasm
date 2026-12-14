#include "rhino/interactive/hosts/overlay/panels.hpp"

#include <boost/scope/scope_fail.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/interactive/hosts/overlay/cells.hpp"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Slot {
    rasm_rhino_handle list;
    std::uint64_t defined;
    std::uint32_t index;
    rasm_rhino_panel panel;

    auto shares(const Slot& other) const -> bool {
        return (panel.tracked.count == 0U ? other.panel.tracked.count == 0U : other.panel.tracked.count != 0U && list == other.list && index == other.index)
               && panel.horizontal == other.panel.horizontal && panel.vertical == other.panel.vertical && panel.flags == other.panel.flags && scene::identical(panel.inset, other.panel.inset);
    }
};

struct Panel_cell {
    rasm_rhino_handle list;
    std::uint32_t index;
    rasm_rhino_cell cell;
    Child child;

    auto same_row(const Panel_cell& other) const -> bool { return list == other.list && cell.panel == other.cell.panel && cell.row == other.cell.row; }

    auto same_place(const Panel_cell& other) const -> bool { return same_row(other) && cell.column == other.cell.column && child.control == other.child.control; }
};

struct Row {
    rasm_rhino_handle list;
    rasm_rhino_scalar shown;
    std::vector<std::shared_ptr<CRhinoUserInterfaceControl>> controls;
    std::shared_ptr<CRhinoUserInterfaceGrid> nested;
};

struct Row_storage : Protected_region::Retire_node {
    std::vector<Row> rows;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Panel final : public CRhinoUserInterfaceGrid, public Protected_region::Retire_node {
public:
    // --- [LIFETIME]

    explicit Panel(Overlay& overlay)
        : CRhinoUserInterfaceGrid{2}, overlay_{overlay.weak_from_this()}, rows_{std::make_shared<Row_storage>()} {
        SetColumnAutoWidth(0);
        SetColumnFlexibleWidth(1, 1.0);
        SetBackgroundClaimsMouse(true);
        SetDisplayOrder(1);
        BindToActiveViewport(overlay.binding.viewport == 0U);
    }

    // --- [SLOTS]

    auto slots() const noexcept [[clang::lifetimebound]] -> const std::vector<Slot>& { return slots_; }

    auto cells() const noexcept [[clang::lifetimebound]] -> const std::vector<Panel_cell>& { return cells_; }

    auto assign(std::vector<Slot> slots) -> void {
        slots_ = std::move(slots);
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        std::ranges::for_each(borrowed(overlay.get()), [&](Overlay& shown) { replace_rows(shown); });
    }

    // --- [DRAWING]

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            const auto overlay = overlay_.lock();
            const auto state = overlay == nullptr ? nullptr : overlay->display.lock();
            const auto list = state == nullptr || slots_.empty() ? nullptr : overlay->list_of(slots_.front().list);
            std::ranges::for_each(borrowed(list.get()), [&](scene::List& first) {
                std::ranges::for_each(borrowed(pipeline.GetRhinoVP()), [&](const CRhinoViewport& viewport) { draw_panel(*overlay, *state, first, viewport, pipeline, now); });
            });
        });
    }

    auto footprint(const CRhinoMouseEventArgs& mouse) const -> std::optional<const ON_4iRect&> {
        const CRhinoViewport* const viewport = mouse.Viewport();
        const auto found = viewport == nullptr ? footprints_.end() : footprints_.find(viewport->RuntimeSerialNumber());
        return borrowed(Visible() && found != footprints_.end() ? &found->second : nullptr);
    }

private:
    auto cells_in(Overlay& overlay) const -> std::vector<Panel_cell> {
        return slots_
               | std::views::transform([&](const Slot& slot) {
                     const std::shared_ptr<scene::List> list = overlay.list_of(slot.list);
                     const std::shared_ptr<const scene::Rows> rows = list == nullptr ? nullptr : list->rows;
                     const std::span<const rasm_rhino_cell> cells = rows == nullptr ? std::span<const rasm_rhino_cell>{} : std::span<const rasm_rhino_cell>{rows->cells};
                     return scene::indices_of(cells) | std::views::filter([&](std::uint32_t index) { return cells[index].panel == slot.index; }) | std::views::transform([&](std::uint32_t index) {
                         const rasm_rhino_cell_kind kind = cells[index].kind;
                         const auto held = std::ranges::find_if(cells_, [&](const Panel_cell& other) { return other.list == slot.list && other.index == index && other.cell.kind == kind; });
                         return Panel_cell{
                             .list = slot.list,
                             .index = index,
                             .cell = cells[index],
                             .child = held != cells_.end() ? held->child : cell_of(overlay.shared_from_this(), slot.list, index, kind),
                         };
                     }) | std::ranges::to<std::vector>();
                 })
               | std::views::join
               | std::ranges::to<std::vector>();
    }

    auto replace_rows(Overlay& overlay) -> void {
        const std::vector<Panel_cell> prior = std::exchange(cells_, cells_in(overlay));
        std::ranges::for_each(cells_, [](Panel_cell& cell) { cell.child.focusable.get().redefined(); });
        std::ranges::equal(prior, cells_, &Panel_cell::same_place) ? show_rows() : arrange_rows();
    }

    auto rows_in() const { return cells_ | std::views::chunk_by(&Panel_cell::same_row); }

    auto show_rows() -> void {
        auto shown = rows_->rows | std::views::transform(&Row::shown);
        std::ranges::transform(rows_in(), shown.begin(), [](const auto run) { return run.front().cell.shown; });
    }

    auto arrange_rows() -> void {
        Protected_region::end(std::exchange(rows_, std::make_shared<Row_storage>()));
        RemoveAllChildren();
        std::ranges::for_each(rows_in(), [&](const auto run) {
            std::vector<std::shared_ptr<CRhinoUserInterfaceControl>> controls = run | std::views::transform([](const Panel_cell& held) { return held.child.control; }) | std::ranges::to<std::vector>();
            const std::shared_ptr<CRhinoUserInterfaceGrid> nested =
                std::cmp_greater(controls.size(), ColumnCount()) ? std::make_shared<CRhinoUserInterfaceGrid>(static_cast<int>(controls.size()) - 1) : nullptr;
            std::ranges::for_each(borrowed(nested.get()), [&](CRhinoUserInterfaceGrid& grid) {
                std::ranges::for_each(std::views::zip(std::views::iota(0), std::span{controls}.subspan(1U)), [&](const auto column_field) {
                    const auto& [column, field] = column_field;
                    grid.SetColumnFlexibleWidth(column, 1.0);
                    grid.AddChild(field);
                });
                grid.SetPadding(0.0F);
                controls.push_back(nested);
            });
            AddChild(controls.front());
            controls.size() == 1U ? SetChildColumnSpan(ChildCount() - 1, ColumnCount()) : AddChild(controls.back());
            rows_->rows.push_back(Row{.list = run.front().list, .shown = run.front().cell.shown, .controls = std::move(controls), .nested = nested});
        });
    }

    auto draw_panel(Overlay& overlay, const scene::State& state, scene::List& list, const CRhinoViewport& viewport, CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
        std::ranges::for_each(rows_->rows | std::views::chunk_by([](const Row& left, const Row& right) { return left.list == right.list; }), [&](const auto run) {
            const std::shared_ptr<scene::List> held = overlay.list_of(run.front().list);
            const auto reader = borrowed(held.get()).transform([&](scene::List& shown) { return scene::Reader{shown, scene::evaluation_of(shown, pipeline, now), 0U}; });
            std::ranges::for_each(run, [&](const Row& row) {
                const bool shown = reader && evaluate(*reader, row.shown) > 0.0;
                std::ranges::for_each(row.controls, [shown](const auto& control) { control->SetVisible(shown); });
            });
        });
        const rasm_rhino_panel& panel = slots_.front().panel;
        scene::Evaluation& evaluation = scene::evaluation_of(list, pipeline, now);
        const scene::Look look = scene::style_look_of(list, evaluation, panel.style, rasm_rhino_style_state_idle);
        const rasm_rhino_style& style = look.row;
        SetSize(magic_enum::enum_flags_test(panel.flags, rasm_rhino_panel_flags_fills_width) ? (static_cast<float>(viewport.VP().ScreenPortWidth()) / pipeline.DpiScale()) - (2.0F * panel.inset.width)
                                                                                             : panel.width,
            0.0F);
        const bool follows_pointer = magic_enum::enum_flags_test(panel.flags, rasm_rhino_panel_flags_at_pointer) && overlay.pointer && overlay.pointer->viewport == viewport.RuntimeSerialNumber();
        const auto set_anchor = [&] {
            std::ranges::for_each(places_of(scene::Reader{list, evaluation, 0U}, panel.tracked) | std::views::take(1), [&](const ON_3dPoint& point) { SetTrackingPoint(point); });
            const auto horizontal = static_cast<ControlHorizontalAlignment>(panel.horizontal);
            const auto vertical = static_cast<ControlVerticalAlignment>(panel.vertical);
            const CRhinoAppSettings& settings = RhinoApp().AppSettings();
            SetLocation(
                ON_2fPoint{panel.inset.width
                               + (viewport.ShowWorldAxes() && vertical == ControlVerticalAlignment::Bottom && horizontal == ControlHorizontalAlignment::Left
                                       ? static_cast<float>(settings.WorldCoordIconAxisSize() + settings.WorldCoordIconLabelSize())
                                       : 0.0F),
                    panel.inset.height
                        + (settings.DisplayViewportTitles() && vertical == ControlVerticalAlignment::Top && horizontal == ControlHorizontalAlignment::Left ? static_cast<float>(look.extent) : 0.0F)},
                horizontal,
                vertical);
        };
        follows_pointer
            ? SetLocation(ON_2fPoint{overlay.pointer->at.x + panel.inset.width, overlay.pointer->at.y + panel.inset.height}, ControlHorizontalAlignment::Left, ControlVerticalAlignment::Top)
            : set_anchor();
        SetBackgroundColor(ON_Color{look.fill.WindowsRGB()});
        SetBackgroundOpacity(static_cast<float>((1.0 - look.fill.FractionAlpha()) * look.opacity));
        SetBorderColor(scene::with_opacity(look.stroke, look.opacity));
        SetBorderThickness(static_cast<float>(look.width));
        SetCornerRadius(static_cast<float>(look.corner));
        const ON_2fVector inset{std::bit_cast<ON_2dVector>(style.inset)};
        const auto gap = static_cast<float>(style.gap);
        SetPadding(inset.x, inset.y, inset.x, inset.y);
        SetRowSpacing(gap);
        SetColumnSpacing(gap);
        std::ranges::for_each(rows_->rows | std::views::filter([](const Row& held) { return held.nested != nullptr; }), [&](const Row& row) { row.nested->SetColumnSpacing(gap); });
        const ON_4fRect rectangle = ComputedRect(&pipeline, false);
        scene::shade(*state.viewport, pipeline, rectangle, look);
        CRhinoUserInterfaceGrid::Draw(pipeline);
        const unsigned int serial = viewport.RuntimeSerialNumber();
        std::erase_if(footprints_, [bound = IsBoundToActiveViewport(), serial](const auto& held) { return bound && held.first != serial; });
        footprints_.insert_or_assign(serial, scene::pixels_of(rectangle));
    }

    std::weak_ptr<Overlay> overlay_;
    std::vector<Slot> slots_;
    std::vector<Panel_cell> cells_;
    std::shared_ptr<Row_storage> rows_;
    std::flat_map<unsigned int, ON_4iRect> footprints_;
};

}

struct Panels final : public CRhinoMouseCallback {
    explicit Panels(std::weak_ptr<Overlay> shown) noexcept
        : overlay{std::move(shown)} {}

    ~Panels() noexcept override;

    auto OnMouseMove(unsigned int view, UINT, const ON_2iPoint& point, bool) -> void override {
        route(view, no_mouse_button, point, [this](Overlay& shown, CRhinoView& routed, const CRhinoMouseEventArgs& mouse) {
            shown.pointer = Pointer_position{.viewport = mouse.Viewport()->RuntimeSerialNumber(), .at = mouse.MousePositionLP(), .device = mouse.MousePositionDP()};
            const auto follows = [&mouse](const std::shared_ptr<Panel>& grid) {
                return grid->footprint(mouse) && !grid->slots().empty() && magic_enum::enum_flags_test(grid->slots().front().panel.flags, rasm_rhino_panel_flags_at_pointer);
            };
            std::ranges::for_each(grids | std::views::filter(follows) | std::views::take(1), [&routed](const std::shared_ptr<Panel>&) { routed.Redraw(); });
        });
    }

    auto OnBeginMouseDown(unsigned int view, mouse_button button, UINT, const ON_2iPoint& point, bool&) -> void override {
        const auto now = scene::Clock::now();
        route(view, button, point, [now](Overlay& shown, CRhinoView&, const CRhinoMouseEventArgs& mouse) {
            shown.last_at = now;
            return !claims(shown, mouse) && dismiss(shown, mouse, now);
        });
    }

    auto route(unsigned int view, mouse_button button, const ON_2iPoint& point, std::invocable<Overlay&, CRhinoView&, const CRhinoMouseEventArgs&> auto respond) const -> void {
        contain([&] {
            const Protected_region region;
            const auto shown = overlay.lock();
            const auto routed = borrowed(CRhinoView::FromRuntimeSerialNumber(view)).and_then([&shown](CRhinoView& found) {
                return borrowed(shown != nullptr && shown->shows(found.ActiveViewport()) ? &found : nullptr);
            });
            std::ranges::for_each(routed, [&](CRhinoView& found) { std::invoke(respond, *shown, found, CRhinoMouseEventArgs{point.x, point.y, button, &found.ActiveViewport()}); });
        });
    }

    std::weak_ptr<Overlay> overlay;
    std::vector<std::shared_ptr<Panel>> grids{};
};

Panels::~Panels() noexcept {
    contain([this] { std::ranges::for_each(grids, [](const std::shared_ptr<Panel>& grid) { retire(*grid); }); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Placing {
    std::shared_ptr<Panel> grid;
    std::vector<Slot> slots;
    bool fresh;
    bool adopted{};
};

auto group_slots(const Overlay& overlay) -> std::vector<std::vector<Slot>> {
    std::vector<std::vector<Slot>> groups;
    std::ranges::for_each(overlay.lists, [&](const std::shared_ptr<scene::List>& list) {
        std::ranges::for_each(std::views::zip(std::views::iota(0U), list->rows->panels), [&](const auto entry) {
            const auto& [index, panel] = entry;
            const Slot slot{.list = list->handle, .defined = list->defined, .index = index, .panel = panel};
            const auto joined = std::ranges::find_if(groups, [&slot](const std::vector<Slot>& group) { return group.front().shares(slot); });
            (joined != groups.end() ? *joined : groups.emplace_back()).push_back(slot);
        });
    });
    return groups;
}

auto rebuild_grids(Overlay& overlay, Panels& panels, std::vector<std::vector<Slot>> groups) -> void {
    std::vector<Placing> placings = groups | std::views::as_rvalue | std::views::transform([&](std::vector<Slot> group) {
        const auto kept = std::ranges::find_if(panels.grids, [&group](const std::shared_ptr<Panel>& grid) { return grid->slots().front().shares(group.front()); });
        const bool fresh = kept == panels.grids.end();
        return Placing{.grid = fresh ? std::make_shared<Panel>(overlay) : *kept, .slots = std::move(group), .fresh = fresh};
    }) | std::ranges::to<std::vector>();
    const boost::scope::scope_fail rollback{[&placings] noexcept {
        std::ranges::for_each(placings | std::views::filter(&Placing::adopted), [](Placing& placing) {
            contain([&placing] {
                retire(*placing.grid);
                Protected_region::end(std::move(placing.grid));
            });
        });
    }};
    std::ranges::for_each(placings, [&overlay](Placing& placing) {
        placing.grid->assign(std::move(placing.slots));
        placing.adopted = placing.fresh && adopt(overlay.binding, placing.grid);
    });
    std::vector<std::shared_ptr<Panel>> next_grids =
        placings | std::views::filter([](const Placing& placing) { return !placing.fresh || placing.adopted; }) | std::views::transform(&Placing::grid) | std::ranges::to<std::vector>();
    std::vector<std::shared_ptr<Panel>> stale_panels =
        panels.grids | std::views::filter([&next_grids](const std::shared_ptr<Panel>& held) { return !std::ranges::contains(next_grids, held); }) | std::ranges::to<std::vector>();
    panels.grids = std::move(next_grids);
    std::ranges::for_each(stale_panels, [](std::shared_ptr<Panel>& stale) {
        retire(*stale);
        Protected_region::end(std::move(stale));
    });
}

}

auto layout(Overlay& overlay) -> void {
    overlay.targets = overlay.lists | std::views::transform([](const std::shared_ptr<scene::List>& list) {
        return Target{.list = list->handle, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list->rows->parts.size())}, .cell = false};
    }) | std::ranges::to<std::vector>();
    overlay.layout_revision += 1U;
    const auto panels = overlay.panels != nullptr ? overlay.panels : (!overlay.lists.empty() ? std::make_shared<Panels>(overlay.weak_from_this()) : nullptr);
    std::ranges::for_each(borrowed(panels.get()), [&](Panels& present) {
        rebuild_grids(overlay, present, group_slots(overlay));
        overlay.panels = panels;
        present.Enable(std::ranges::any_of(present.grids | std::views::transform(&Panel::slots) | std::views::join,
            [](const Slot& slot) { return magic_enum::enum_flags_test(slot.panel.flags, rasm_rhino_panel_flags_at_pointer) || slot.panel.dismissed.count != 0U; }));
    });
}

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool {
    return overlay.panels != nullptr && std::ranges::any_of(overlay.panels->grids, [&mouse](const std::shared_ptr<Panel>& grid) {
        return grid->footprint(mouse).transform([&](const ON_4iRect& bounds) { return mouse.IsMouseOver(bounds, false); }).value_or(false);
    });
}

namespace {

auto dismissals_of(const Panels& panels, const CRhinoMouseEventArgs& mouse) -> std::optional<Raising> {
    std::vector<Raised> edits = panels.grids
                                | std::views::filter([&mouse](const std::shared_ptr<Panel>& grid) { return grid->footprint(mouse).has_value(); })
                                | std::views::transform(&Panel::slots)
                                | std::views::join
                                | std::views::filter([](const Slot& slot) { return slot.panel.dismissed.count != 0U; })
                                | std::views::transform([](const Slot& slot) { return Raised{.defined = slot.defined, .list = slot.list, .edit = slot.panel.dismissed.first}; })
                                | std::ranges::to<std::vector>();
    return edits.empty() ? std::nullopt : std::optional{Raising{.edits = std::move(edits)}};
}

}

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> bool {
    const auto dismissals = borrowed(overlay.panels.get()).and_then([&mouse](const Panels& panels) { return dismissals_of(panels, mouse); });
    std::ranges::for_each(dismissals, [&](const Raising& raising) {
        const auto ran = run(overlay, mouse, raising, now);
        std::ranges::for_each(borrowed(mouse.Viewport()->ParentView()), [](CRhinoView& shown) { shown.Redraw(); });
        return ran;
    });
    return dismissals.has_value();
}

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, Direction direction, scene::Clock::time_point now) -> bool {
    return borrowed(overlay.panels.get())
        .transform([&](const Panels& panels) {
            auto cells = panels.grids | std::views::filter([](const std::shared_ptr<Panel>& grid) { return grid->Visible(); }) | std::views::transform(&Panel::cells) | std::views::join;
            const auto enters = [&](const Panel_cell& cell) { return cell.child.control->Visible() && cell.child.focusable.get().enter(document, direction, now); };
            return direction == Direction::forward ? std::ranges::any_of(cells, enters) : std::ranges::any_of(cells | std::views::reverse, enters);
        })
        .value_or(false);
}

}
