#include <algorithm>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/ui/state.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Slot {
    RasmRhinoHandle list;
    std::uint32_t panel;
};

struct PanelCell {
    RasmRhinoHandle list;
    std::uint32_t cell;
    RasmRhinoCellKind kind;
    Child child;
};

struct Row {
    RasmRhinoHandle list;
    RasmRhinoScalar shown;
    std::vector<std::shared_ptr<CRhinoUserInterfaceControl>> controls;
};

struct Footprint {
    unsigned int viewport;
    ON_4iRect rectangle;
};

struct Group {
    RasmRhinoPanel placement;
    std::vector<Slot> slots;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shares(const RasmRhinoPanel& left, const RasmRhinoPanel& right) -> bool {
    return left.tracked.count == 0U && right.tracked.count == 0U && left.horizontal == right.horizontal && left.vertical == right.vertical && left.flags == right.flags
           && display::equal(static_cast<double>(left.inset_x), static_cast<double>(right.inset_x)) && display::equal(static_cast<double>(left.inset_y), static_cast<double>(right.inset_y));
}

auto reuse(const std::vector<PanelCell>& prior, const std::shared_ptr<Overlay>& overlay, RasmRhinoHandle list, std::uint32_t cell, RasmRhinoCellKind kind) -> PanelCell {
    const auto found = std::ranges::find_if(prior, [&](const PanelCell& held) { return held.list == list && held.cell == cell && held.kind == kind; });
    return PanelCell{.list = list, .cell = cell, .kind = kind, .child = found != prior.end() ? found->child : cell_of(overlay, list, cell, kind)};
}

auto nest(std::span<const std::shared_ptr<CRhinoUserInterfaceControl>> fields) -> std::shared_ptr<CRhinoUserInterfaceControl> {
    const std::shared_ptr<CRhinoUserInterfaceGrid> nested = std::make_shared<CRhinoUserInterfaceGrid>(static_cast<int>(fields.size()));
    for (const auto [column, field] : std::views::zip(std::views::iota(0), fields)) {
        nested->SetColumnFlexibleWidth(column, 1.0);
        nested->AddChild(field);
    }
    nested->SetBackgroundOpacity(0.0F);
    nested->SetBorderThickness(0.0F);
    nested->SetPadding(0.0F);
    return nested;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Panel final : public CRhinoUserInterfaceGrid {
public:
    // --- [LIFETIME]

    Panel(std::weak_ptr<Overlay> overlay, const RasmRhinoPanel& placement) noexcept
        : CRhinoUserInterfaceGrid{2}, overlay_{std::move(overlay)}, placement_{placement} {
        SetColumnAutoWidth(0);
        SetColumnFlexibleWidth(1, 1.0);
        SetBackgroundClaimsMouse(true);
        SetDisplayOrder(1);
    }

    // --- [SLOTS]

    auto placement() const noexcept [[clang::lifetimebound]] -> const RasmRhinoPanel& { return placement_; }

    auto slots() const noexcept [[clang::lifetimebound]] -> const std::vector<Slot>& { return slots_; }

    auto cells() const noexcept [[clang::lifetimebound]] -> const std::vector<PanelCell>& { return cells_; }

    auto assign(std::vector<Slot> slots) -> void {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        if (overlay == nullptr) {
            return;
        }
        const std::vector<PanelCell> prior = std::exchange(cells_, {});
        ProtectedRegion::end(std::make_shared<std::vector<Row>>(std::exchange(rows_, {})));
        RemoveAllChildren();
        slots_ = std::move(slots);
        for (const Slot& slot : slots_) {
            const std::shared_ptr<display::List> list = overlay->list_of(slot.list);
            if (list == nullptr) {
                continue;
            }
            for (const auto run : std::views::indices(static_cast<std::uint32_t>(list->rows.cells.size())) | std::views::filter([&](std::uint32_t cell) {
                                      return list->rows.cells[cell].panel == slot.panel;
                                  }) | std::views::chunk_by([&](std::uint32_t left, std::uint32_t right) { return list->rows.cells[left].row == list->rows.cells[right].row; })) {
                const std::vector<PanelCell> built =
                    run | std::views::transform([&](std::uint32_t cell) { return reuse(prior, overlay, slot.list, cell, list->rows.cells[cell].kind); }) | std::ranges::to<std::vector>();
                std::vector<std::shared_ptr<CRhinoUserInterfaceControl>> controls =
                    built | std::views::transform(&PanelCell::child) | std::views::transform(&Child::control) | std::ranges::to<std::vector>();
                if (controls.size() > 2U) {
                    controls.push_back(nest(std::span{controls}.subspan(1U)));
                }
                AddChild(controls.front());
                if (controls.size() == 1U) {
                    SetChildColumnSpan(ChildCount() - 1, 2);
                } else {
                    AddChild(controls.back());
                }
                cells_.append_range(built);
                rows_.push_back(Row{.list = slot.list, .shown = list->rows.cells[run.front()].shown, .controls = std::move(controls)});
            }
        }
    }

    // --- [DRAWING]

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
        const std::shared_ptr<display::List> list = state == nullptr || slots_.empty() ? nullptr : overlay->list_of(slots_.front().list);
        const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
        if (list == nullptr || viewport == nullptr) {
            return;
        }
        const display::Clock::time_point now = display::Clock::now();
        for (const Row& row : rows_) {
            const std::shared_ptr<display::List> held = overlay->list_of(row.list);
            const bool shown = held != nullptr && display::evaluate(*held, display::evaluation_of(*held, pipeline, now), 0U, row.shown) > 0.0;
            for (const std::shared_ptr<CRhinoUserInterfaceControl>& control : row.controls) {
                control->SetVisible(shown);
            }
        }
        const RasmRhinoPanel& panel = list->rows.panels[slots_.front().panel];
        display::Evaluation& evaluation = display::evaluation_of(*list, pipeline, now);
        const display::Look look = display::style_look_of(*list, evaluation, panel.style, RasmRhinoStyleStateIdle);
        const RasmRhinoStyle& style = look.row;
        SetSize(has_flag(panel.flags, RasmRhinoPanelFlagBitsFillsWidth) ? (static_cast<float>(viewport->VP().ScreenPortWidth()) / pipeline.DpiScale()) - (2.0F * panel.inset_x) : panel.width, 0.0F);
        if (has_flag(panel.flags, RasmRhinoPanelFlagBitsAtPointer) && overlay->pointer && overlay->pointer->viewport == viewport->RuntimeSerialNumber()) {
            SetLocation(ON_2fPoint{overlay->pointer->at.x + panel.inset_x, overlay->pointer->at.y + panel.inset_y}, ControlHorizontalAlignment::Left, ControlVerticalAlignment::Top);
        } else {
            if (panel.tracked.count == 3U) {
                const std::span<const RasmRhinoScalar> tracked = display::slice(list->rows.scalars, panel.tracked);
                SetTrackingPoint(
                    ON_3dPoint{display::evaluate(*list, evaluation, 0U, tracked[0]), display::evaluate(*list, evaluation, 0U, tracked[1]), display::evaluate(*list, evaluation, 0U, tracked[2])});
            }
            const auto horizontal = static_cast<ControlHorizontalAlignment>(panel.horizontal);
            const auto vertical = static_cast<ControlVerticalAlignment>(panel.vertical);
            const CRhinoAppSettings& settings = RhinoApp().AppSettings();
            SetLocation(
                ON_2fPoint{
                    panel.inset_x
                        + (viewport->ShowWorldAxes() && vertical == ControlVerticalAlignment::Bottom && horizontal == ControlHorizontalAlignment::Left
                               ? static_cast<float>(settings.WorldCoordIconAxisSize() + settings.WorldCoordIconLabelSize())
                               : 0.0F),
                    panel.inset_y
                        + (settings.DisplayViewportTitles() && vertical == ControlVerticalAlignment::Top && horizontal == ControlHorizontalAlignment::Left ? static_cast<float>(look.extent) : 0.0F)},
                horizontal,
                vertical);
        }
        SetBackgroundColor(look.fill);
        SetBackgroundOpacity(static_cast<float>((1.0 - look.fill.FractionAlpha()) * look.opacity));
        SetBorderColor(look.stroke);
        SetBorderThickness(static_cast<float>(look.width));
        SetCornerRadius(static_cast<float>(look.corner));
        SetPadding(style.inset_x, style.inset_y, style.inset_x, style.inset_y);
        SetRowSpacing(style.gap);
        SetColumnSpacing(style.gap);
        const ON_4fRect rectangle = ComputedRect(&pipeline, false);
        display::shade(*state, pipeline, rectangle, look);
        CRhinoUserInterfaceGrid::Draw(pipeline);
        std::erase_if(footprints_, [serial = viewport->RuntimeSerialNumber()](const Footprint& footprint) { return footprint.viewport == serial; });
        footprints_.push_back(Footprint{.viewport = viewport->RuntimeSerialNumber(), .rectangle = display::pixels_of(rectangle)});
    }

    auto covers(const CRhinoMouseEventArgs& mouse) const -> bool {
        const CRhinoViewport* const viewport = mouse.Viewport();
        return Visible() && viewport != nullptr
               && std::ranges::any_of(footprints_, [&](const Footprint& footprint) { return footprint.viewport == viewport->RuntimeSerialNumber() && mouse.IsMouseOver(footprint.rectangle, false); });
    }

private:
    std::weak_ptr<Overlay> overlay_;
    RasmRhinoPanel placement_;
    std::vector<Slot> slots_;
    std::vector<PanelCell> cells_;
    std::vector<Row> rows_;
    std::vector<Footprint> footprints_;
};

class PointerCallback final : public CRhinoMouseCallback {
public:
    explicit PointerCallback(std::weak_ptr<Overlay> overlay) noexcept
        : overlay_{std::move(overlay)} {}

    auto OnMouseMove(unsigned int view, UINT, const ON_2iPoint& point, bool) -> void override;

    auto OnBeginMouseDown(unsigned int view, mouse_button button, UINT, const ON_2iPoint& point, bool&) -> void override {
        const ProtectedRegion region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const CRhinoView* const found = CRhinoView::FromRuntimeSerialNumber(view);
        if (overlay == nullptr || found == nullptr) {
            return;
        }
        const CRhinoMouseEventArgs mouse{point.x, point.y, button, &found->ActiveViewport()};
        if (!claims(*overlay, mouse)) {
            dismiss(*overlay, mouse, display::Clock::now());
        }
    }

private:
    std::weak_ptr<Overlay> overlay_;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

struct Panels {
    Panels(const Panels&) = delete("panel grids live in a document at their address");
    Panels(Panels&&) = delete("panel grids live in a document at their address");
    auto operator=(const Panels&) -> Panels& = delete("panel grids live in a document at their address");
    auto operator=(Panels&&) -> Panels& = delete("panel grids live in a document at their address");

    explicit Panels(std::weak_ptr<Overlay> overlay) noexcept
        : pointer_callback{std::move(overlay)} {}

    ~Panels() {
        for (const std::shared_ptr<Panel>& grid : grids) {
            retire(*grid);
        }
    }

    std::vector<std::shared_ptr<Panel>> grids;
    PointerCallback pointer_callback;
};

namespace {

auto PointerCallback::OnMouseMove(unsigned int view, UINT, const ON_2iPoint& point, bool) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoView* const found = CRhinoView::FromRuntimeSerialNumber(view);
    if (overlay != nullptr && found != nullptr) {
        overlay->pointer = PointerPosition{.viewport = found->ActiveViewport().RuntimeSerialNumber(), .at = ON_2fPoint{static_cast<float>(point.x), static_cast<float>(point.y)}};
        if (std::ranges::any_of(overlay->panels->grids, [](const std::shared_ptr<Panel>& grid) { return grid->Visible() && has_flag(grid->placement().flags, RasmRhinoPanelFlagBitsAtPointer); })) {
            found->Redraw();
        }
    }
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout(Overlay& overlay) -> void {
    if (overlay.panels == nullptr) {
        overlay.panels = std::make_shared<Panels>(overlay.weak_from_this());
    }
    Panels& panels = *overlay.panels;
    std::vector<Group> groups;
    for (const RasmRhinoHandle handle : overlay.lists) {
        const std::shared_ptr<display::List> list = overlay.list_of(handle);
        for (const auto [index, panel] : std::views::zip(std::views::iota(0U), list == nullptr ? std::span<const RasmRhinoPanel>{} : std::span<const RasmRhinoPanel>{list->rows.panels})) {
            const auto joined = std::ranges::find_if(groups, [&panel](const Group& group) { return shares(group.placement, panel); });
            if (joined != groups.end()) {
                joined->slots.push_back(Slot{.list = handle, .panel = index});
            } else {
                groups.push_back(Group{.placement = panel, .slots = {Slot{.list = handle, .panel = index}}});
            }
        }
    }
    std::vector<std::shared_ptr<Panel>> prior = std::exchange(panels.grids, {});
    for (Group& group : groups) {
        const auto kept = std::ranges::find_if(prior, [&group](const std::shared_ptr<Panel>& grid) { return grid != nullptr && shares(grid->placement(), group.placement); });
        std::shared_ptr<Panel> grid = kept != prior.end() ? std::exchange(*kept, nullptr) : std::make_shared<Panel>(overlay.weak_from_this(), group.placement);
        if (kept == prior.end()) {
            grid->BindToActiveViewport(overlay.binding.viewport == 0U);
            if (!adopt(overlay.binding, grid)) {
                continue;
            }
        }
        grid->assign(std::move(group.slots));
        panels.grids.push_back(std::move(grid));
    }
    for (std::shared_ptr<Panel>& stale : prior) {
        if (stale != nullptr) {
            retire(*stale);
            ProtectedRegion::end(std::move(stale));
        }
    }
    panels.pointer_callback.Enable(std::ranges::any_of(
        panels.grids, [](const std::shared_ptr<Panel>& grid) { return has_flag(grid->placement().flags, RasmRhinoPanelFlagBitsAtPointer) || grid->placement().dismissed.count != 0U; }));
}

auto claims(const Overlay& overlay, const CRhinoMouseEventArgs& mouse) -> bool {
    return overlay.panels != nullptr && std::ranges::any_of(overlay.panels->grids, [&mouse](const std::shared_ptr<Panel>& grid) { return grid->covers(mouse); });
}

auto dismiss(Overlay& overlay, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> bool {
    if (overlay.panels == nullptr) {
        return false;
    }
    std::vector<Waiting> dismissals = overlay.panels->grids | std::views::filter([](const std::shared_ptr<Panel>& grid) { return grid->Visible(); }) | std::views::transform(&Panel::slots)
                                      | std::views::join | std::views::filter([&overlay](const Slot& slot) {
                                            const std::shared_ptr<display::List> list = overlay.list_of(slot.list);
                                            return list != nullptr && list->rows.panels[slot.panel].dismissed.count != 0U;
                                        })
                                      | std::views::transform([&overlay](const Slot& slot) {
                                            return Waiting{.list = slot.list, .action = Raising{.text = {}, .edit = overlay.list_of(slot.list)->rows.panels[slot.panel].dismissed.first}};
                                        })
                                      | std::ranges::to<std::vector>();
    const bool dismissing = !dismissals.empty();
    for (Waiting waiting : dismissals | std::views::as_rvalue) {
        run(overlay, mouse, std::move(waiting), now);
    }
    return dismissing;
}

auto enter_panels(const Overlay& overlay, CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool {
    if (overlay.panels == nullptr) {
        return false;
    }
    auto cells = overlay.panels->grids | std::views::filter([](const std::shared_ptr<Panel>& grid) { return grid->Visible(); }) | std::views::transform(&Panel::cells) | std::views::join;
    const auto enters = [&](const PanelCell& cell) { return cell.child.control->Visible() && cell.child.focusable.get().enter(document, forward, now); };
    return forward ? std::ranges::any_of(cells, enters) : std::ranges::any_of(cells | std::views::reverse, enters);
}

}
