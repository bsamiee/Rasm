#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/interactive/hosts/overlay/panels.hpp"

#include <boost/scope/scope_fail.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <flat_map>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/handles.hpp"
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
        if (overlay == nullptr) {
            return;
        }
        std::shared_ptr<Row_storage> replacement = std::make_shared<Row_storage>();
        const std::vector<Panel_cell> prior = std::exchange(cells_, {});
        Protected_region::end(std::exchange(rows_, std::move(replacement)));
        RemoveAllChildren();
        for (const Slot& slot : slots_) {
            const std::shared_ptr<scene::List> list = overlay->list_of(slot.list);
            const std::shared_ptr<const scene::Rows> rows = list == nullptr ? nullptr : list->rows;
            const std::span<const rasm_rhino_cell> cells = rows == nullptr ? std::span<const rasm_rhino_cell>{} : std::span<const rasm_rhino_cell>{rows->cells};
            cells_.append_range(
                scene::indices_of(cells) | std::views::filter([&](std::uint32_t index) { return cells[index].panel == slot.index; }) | std::views::transform([&](std::uint32_t index) {
                    const auto held = std::ranges::find_if(prior, [&](const Panel_cell& other) { return other.list == slot.list && other.index == index && other.cell.kind == cells[index].kind; });
                    return Panel_cell{.list = slot.list, .index = index, .cell = cells[index], .child = held != prior.end() ? held->child : cell_of(overlay, slot.list, index, cells[index].kind)};
                }));
        }
        for (const auto run : cells_ | std::views::chunk_by([](const Panel_cell& left, const Panel_cell& right) {
                                  return left.list == right.list && left.cell.panel == right.cell.panel && left.cell.row == right.cell.row;
                              })) {
            std::vector<std::shared_ptr<CRhinoUserInterfaceControl>> controls = run | std::views::transform([](const Panel_cell& held) { return held.child.control; }) | std::ranges::to<std::vector>();
            const std::shared_ptr<CRhinoUserInterfaceGrid> nested =
                std::cmp_greater(controls.size(), ColumnCount()) ? std::make_shared<CRhinoUserInterfaceGrid>(static_cast<int>(controls.size()) - 1) : nullptr;
            if (nested != nullptr) {
                for (const auto [column, field] : std::views::zip(std::views::iota(0), std::span{controls}.subspan(1U))) {
                    nested->SetColumnFlexibleWidth(column, 1.0);
                    nested->AddChild(field);
                }
                nested->SetPadding(0.0F);
                controls.push_back(nested);
            }
            AddChild(controls.front());
            if (controls.size() == 1U) {
                SetChildColumnSpan(ChildCount() - 1, ColumnCount());
            } else {
                AddChild(controls.back());
            }
            rows_->rows.push_back(Row{.list = run.front().list, .shown = run.front().cell.shown, .controls = std::move(controls), .nested = nested});
        }
    }

    // --- [DRAWING]

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] { draw_panel(pipeline, now); });
    }

    auto covers(const CRhinoMouseEventArgs& mouse) const -> bool {
        const CRhinoViewport* const viewport = mouse.Viewport();
        const auto found = viewport == nullptr ? footprints_.end() : footprints_.find(viewport->RuntimeSerialNumber());
        return Visible() && found != footprints_.end() && mouse.IsMouseOver(found->second, false);
    }

private:
    auto draw_panel(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<scene::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
        const std::shared_ptr<scene::List> list = state == nullptr || slots_.empty() ? nullptr : overlay->list_of(slots_.front().list);
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        if (list == nullptr || viewport == nullptr) {
            return;
        }
        for (const Row& row : rows_->rows) {
            const std::shared_ptr<scene::List> held = overlay->list_of(row.list);
            const bool shown = held != nullptr && evaluate(scene::Reader{*held, scene::evaluation_of(*held, pipeline, now), 0U}, row.shown) > 0.0;
            for (const std::shared_ptr<CRhinoUserInterfaceControl>& control : row.controls) {
                control->SetVisible(shown);
            }
        }
        const rasm_rhino_panel& panel = slots_.front().panel;
        scene::Evaluation& evaluation = scene::evaluation_of(*list, pipeline, now);
        const scene::Look look = scene::style_look_of(*list, evaluation, panel.style, rasm_rhino_style_state_idle);
        const rasm_rhino_style& style = look.row;
        SetSize(magic_enum::enum_flags_test(panel.flags, rasm_rhino_panel_flags_fills_width) ? (static_cast<float>(viewport->VP().ScreenPortWidth()) / pipeline.DpiScale()) - (2.0F * panel.inset.width)
                                                                                             : panel.width,
                0.0F);
        if (magic_enum::enum_flags_test(panel.flags, rasm_rhino_panel_flags_at_pointer) && overlay->pointer && overlay->pointer->viewport == viewport->RuntimeSerialNumber()) {
            SetLocation(ON_2fPoint{overlay->pointer->at.x + panel.inset.width, overlay->pointer->at.y + panel.inset.height}, ControlHorizontalAlignment::Left, ControlVerticalAlignment::Top);
        } else {
            if (panel.tracked.count != 0U) {
                SetTrackingPoint(places_of(scene::Reader{*list, evaluation, 0U}, panel.tracked)[0]);
            }
            const auto horizontal = static_cast<ControlHorizontalAlignment>(panel.horizontal);
            const auto vertical = static_cast<ControlVerticalAlignment>(panel.vertical);
            const CRhinoAppSettings& settings = RhinoApp().AppSettings();
            SetLocation(
                ON_2fPoint{
                    panel.inset.width
                        + (viewport->ShowWorldAxes() && vertical == ControlVerticalAlignment::Bottom && horizontal == ControlHorizontalAlignment::Left
                               ? static_cast<float>(settings.WorldCoordIconAxisSize() + settings.WorldCoordIconLabelSize())
                               : 0.0F),
                    panel.inset.height
                        + (settings.DisplayViewportTitles() && vertical == ControlVerticalAlignment::Top && horizontal == ControlHorizontalAlignment::Left ? static_cast<float>(look.extent) : 0.0F)},
                horizontal,
                vertical);
        }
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
        for (const Row& row : rows_->rows | std::views::filter([](const Row& held) { return held.nested != nullptr; })) {
            row.nested->SetColumnSpacing(gap);
        }
        const ON_4fRect rectangle = ComputedRect(&pipeline, false);
        scene::shade(*state->viewport, pipeline, rectangle, look);
        CRhinoUserInterfaceGrid::Draw(pipeline);
        if (IsBoundToActiveViewport()) {
            footprints_.clear();
        }
        footprints_.insert_or_assign(viewport->RuntimeSerialNumber(), scene::pixels_of(rectangle));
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
        contain([&] {
            const std::shared_ptr<Overlay> shown = overlay.lock();
            CRhinoView* const found = CRhinoView::FromRuntimeSerialNumber(view);
            if (shown == nullptr || found == nullptr) {
                return;
            }
            shown->pointer = Pointer_position{.viewport = found->ActiveViewport().RuntimeSerialNumber(), .at = ON_2fPoint{static_cast<float>(point.x), static_cast<float>(point.y)}};
            if (std::ranges::any_of(grids, [](const std::shared_ptr<Panel>& grid) {
                    return grid->Visible() && !grid->slots().empty() && magic_enum::enum_flags_test(grid->slots().front().panel.flags, rasm_rhino_panel_flags_at_pointer);
                })) {
                found->Redraw();
            }
        });
    }

    auto OnBeginMouseDown(unsigned int view, mouse_button button, UINT, const ON_2iPoint& point, bool&) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            const Protected_region region;
            const std::shared_ptr<Overlay> shown = overlay.lock();
            CRhinoView* const found = CRhinoView::FromRuntimeSerialNumber(view);
            if (shown == nullptr || found == nullptr) {
                return;
            }
            shown->last_at = now;
            const CRhinoMouseEventArgs mouse{point.x, point.y, button, &found->ActiveViewport()};
            if (!claims(*shown, mouse) && dismiss(*shown, mouse, now)) {
                found->Redraw();
            }
        });
    }

    std::weak_ptr<Overlay> overlay;
    std::vector<std::shared_ptr<Panel>> grids{};
};

Panels::~Panels() noexcept {
    contain([this] {
        for (const std::shared_ptr<Panel>& grid : grids) {
            retire(*grid);
        }
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto group_slots(const Overlay& overlay) -> std::vector<std::vector<Slot>> {
    std::vector<std::vector<Slot>> groups;
    for (const rasm_rhino_handle handle : overlay.lists) {
        const std::shared_ptr<scene::List> list = overlay.list_of(handle);
        for (const auto [index, panel] : std::views::zip(std::views::iota(0U), list == nullptr ? std::span<const rasm_rhino_panel>{} : std::span<const rasm_rhino_panel>{list->rows->panels})) {
            const Slot slot{.list = handle, .index = index, .panel = panel};
            const auto joined = std::ranges::find_if(groups, [&slot](const std::vector<Slot>& group) { return group.front().shares(slot); });
            (joined != groups.end() ? *joined : groups.emplace_back()).push_back(slot);
        }
    }
    return groups;
}

auto rebuild_grids(Overlay& overlay, Panels& panels, std::vector<std::vector<Slot>>& groups) -> void {
    std::vector<std::shared_ptr<Panel>> fresh_adopted;
    fresh_adopted.reserve(groups.size());
    const boost::scope::scope_fail rollback{[&fresh_adopted] noexcept {
        for (std::shared_ptr<Panel>& grid : fresh_adopted) {
            contain([&grid] {
                retire(*grid);
                Protected_region::end(std::move(grid));
            });
        }
    }};
    std::vector<std::shared_ptr<Panel>> next_grids = groups
                                                     | std::views::transform([&](std::vector<Slot>& group) -> std::shared_ptr<Panel> {
                                                           const auto kept =
                                                               std::ranges::find_if(panels.grids, [&group](const std::shared_ptr<Panel>& grid) { return grid->slots().front().shares(group.front()); });
                                                           if (kept != panels.grids.end()) {
                                                               (*kept)->assign(std::move(group));
                                                               return *kept;
                                                           }
                                                           std::shared_ptr<Panel> grid = std::make_shared<Panel>(overlay);
                                                           grid->assign(std::move(group));
                                                           if (adopt(overlay.binding, grid)) {
                                                               fresh_adopted.push_back(grid);
                                                           } else {
                                                               grid.reset();
                                                           }
                                                           return grid;
                                                       })
                                                     | std::views::filter([](const std::shared_ptr<Panel>& grid) { return grid != nullptr; })
                                                     | std::ranges::to<std::vector>();
    std::vector<std::shared_ptr<Panel>> stale_panels =
        panels.grids | std::views::filter([&next_grids](const std::shared_ptr<Panel>& held) { return !std::ranges::contains(next_grids, held); }) | std::ranges::to<std::vector>();
    panels.grids = std::move(next_grids);
    for (std::shared_ptr<Panel>& stale : stale_panels) {
        retire(*stale);
        Protected_region::end(std::move(stale));
    }
}

}

auto layout(Overlay& overlay) -> void {
    if (overlay.lists.empty() && overlay.panels == nullptr) {
        return;
    }
    std::vector<std::vector<Slot>> groups = group_slots(overlay);
    std::shared_ptr<Panels> created = overlay.panels == nullptr ? std::make_shared<Panels>(overlay.weak_from_this()) : overlay.panels;
    rebuild_grids(overlay, *created, groups);
    if (overlay.panels == nullptr) {
        overlay.panels = std::move(created);
    }
    overlay.panels->Enable(std::ranges::any_of(overlay.panels->grids | std::views::transform(&Panel::slots) | std::views::join,
                                               [](const Slot& slot) { return magic_enum::enum_flags_test(slot.panel.flags, rasm_rhino_panel_flags_at_pointer) || slot.panel.dismissed.count != 0U; }));
}

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool {
    return overlay.panels != nullptr && std::ranges::any_of(overlay.panels->grids, [&mouse](const std::shared_ptr<Panel>& grid) { return grid->covers(mouse); });
}

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> bool {
    if (overlay.panels == nullptr) {
        return false;
    }
    std::vector<Waiting> dismissals = overlay.panels->grids
                                      | std::views::filter([](const std::shared_ptr<Panel>& grid) { return grid->Visible(); })
                                      | std::views::transform(&Panel::slots)
                                      | std::views::join
                                      | std::views::filter([](const Slot& slot) { return slot.panel.dismissed.count != 0U; })
                                      | std::views::transform([](const Slot& slot) { return Waiting{.list = slot.list, .action = Raising{.text = {}, .edit = slot.panel.dismissed.first}}; })
                                      | std::ranges::to<std::vector>();
    for (Waiting waiting : dismissals | std::views::as_rvalue) {
        run(overlay, mouse, std::move(waiting), now);
    }
    return !dismissals.empty();
}

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, bool forward, scene::Clock::time_point now) -> bool {
    if (overlay.panels == nullptr) {
        return false;
    }
    auto cells = overlay.panels->grids | std::views::filter([](const std::shared_ptr<Panel>& grid) { return grid->Visible(); }) | std::views::transform(&Panel::cells) | std::views::join;
    const auto enters = [&](const Panel_cell& cell) { return cell.child.control->Visible() && cell.child.focusable.get().enter(document, forward, now); };
    return forward ? std::ranges::any_of(cells, enters) : std::ranges::any_of(cells | std::views::reverse, enters);
}

}
