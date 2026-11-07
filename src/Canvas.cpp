#include "includes.hpp"
#include "canvas/Canvas.hpp"
#include "canvas/Config.hpp"
#include "canvas/Binds.hpp"

// ----------------------------------------------------------------------------------------------- //
// CCanvasPlugin
// ----------------------------------------------------------------------------------------------- //

namespace InfiniteCanvas {

// Warp gate: blocks foreign (non-forced) cursor warps while m_blockWarps is set.
// Unlike the previous attempt, this hook does NOTHING else — no focus calls, no emits,
// no re-entrancy — it simply returns without warping, and is only armed while a camera
// animation is in flight. Hyprland's own init warps (before the plugin loads, or while
// m_blockWarps is false) pass through untouched.
using WarpToFn = void (*)(const Pointer::CPointerController*, const Vector2D&, bool);
static WarpToFn g_origWarpTo = nullptr;
static bool     g_blockWarps = false;

static void hookedWarpTo(const Pointer::CPointerController* self, const Vector2D& pos, bool force) {
    if (g_blockWarps && !force)
        return; // swallow the warp: keep the cursor where it is
    g_origWarpTo(self, pos, force);
}

CCanvasPlugin::CCanvasPlugin(HANDLE handle) : m_handle(handle) {
    ;
}

CCanvasPlugin::~CCanvasPlugin() {
    if (m_enabled)
        disable(true);
}

void CCanvasPlugin::enable() {
    if (m_enabled)
        return;

    LOG(Log::INFO, "[infinite-canvas] enabling infinite canvas mode");
    m_enabled = true;

    registerFloatAllRule();

    // Remember which windows were ALREADY floating before us: those must stay floating
    // when we disable. Everything else (tiled now or created while enabled) gets tiled
    // back on disable. This fixes: new windows created while enabled stayed floating.
    m_wasFloatingBefore.clear();
    for (const auto& w : Desktop::windowState()->windows()) {
        if (w->mapped() && w->isFloating())
            m_wasFloatingBefore.emplace(w);
    }

    // Float every tiled window on every workspace (they become part of the canvas).
    for (const auto& ws : State::Workspace::state()->workspaces()) {
        if (!ws || !ws->space())
            continue;
        for (const auto& t : ws->space()->targets()) {
            const auto TARGET = t.lock();
            if (!TARGET || !TARGET->window() || !TARGET->window()->mapped() || TARGET->floating())
                continue;
            const auto W = TARGET->window();
            if (const auto R = Config::Actions::floatWindow(Config::Actions::TOGGLE_ACTION_ENABLE, W); !R)
                LOG(Log::WARN, "[infinite-canvas] failed to float window: {}", R.error().message);
        }
    }

    // new windows that map while we're enabled are caught by the rule + this listener.
    setupNewWindowListener();

    notify("infinite canvas: ON", ICON_OK);
}

void CCanvasPlugin::disable(bool onUnload) {
    if (!m_enabled)
        return;

    LOG(Log::INFO, "[infinite-canvas] disabling infinite canvas mode");
    m_enabled = false;

    m_newWindowListener.reset();

    unregisterFloatAllRule();

    // move every panned workspace camera back to the monitor origin so that no window
    // is stranded off-screen when the canvas is gone.
    // NOTE: collect the workspaces first — applyCameraOffset() erases entries from
    // m_cameras (when the offset returns to zero), which would invalidate iterators.
    std::vector<PHLWORKSPACE> camsToReset;
    camsToReset.reserve(m_cameras.size());
    for (const auto& [wsRef, cam] : m_cameras)
        if (const auto ws = wsRef.lock())
            camsToReset.emplace_back(ws);

    for (const auto& ws : camsToReset) {
        // warp (no animation): we are tearing the canvas down
        if (const auto it = m_cameras.find(ws); it != m_cameras.end() && it->second->anim)
            it->second->anim->warp();
        applyCameraOffset(ws, Vector2D{});
    }
    m_cameras.clear();

    // Tile back everything that is floating now but was NOT floating before we enabled.
    // Windows that were already floating when we enabled (or that the user's own rules
    // keep floating) stay floating; everything else — including windows created while
    // we were enabled — returns to the tiled layout, which also pulls them back on-screen.
    for (const auto& w : Desktop::windowState()->windows()) {
        if (!w->mapped() || !w->isFloating())
            continue;
        if (m_wasFloatingBefore.contains(w))
            continue;
        if (const auto R = Config::Actions::floatWindow(Config::Actions::TOGGLE_ACTION_DISABLE, w); !R)
            LOG(Log::WARN, "[infinite-canvas] failed to restore window tiling: {}", R.error().message);
    }
    m_wasFloatingBefore.clear();

    if (!onUnload)
        notify("infinite canvas: OFF", ICON_INFO);
}

void CCanvasPlugin::toggle() {
    if (m_enabled)
        disable();
    else
        enable();
}

void CCanvasPlugin::resetCamera() {
    // snap the camera of the active workspace (the one under the cursor / focused
    // monitor's workspace) back to the origin (0,0 canvas coords), animated.
    if (!m_enabled)
        return;

    PHLWORKSPACE ws;
    const auto   MON = Desktop::focusState()->monitor();
    if (MON)
        ws = workspaceForMonitor(MON);
    if (!ws) {
        const auto PMON2 = monitorAt(mousePos());
        ws               = workspaceForMonitor(PMON2);
    }
    if (!ws) {
        LOG(Log::WARN, "[infinite-canvas] resetCamera: no workspace");
        return;
    }

    const auto cam = cameraFor(ws, false);
    if (!cam || cam->offset == Vector2D{})
        return;

    // block foreign cursor warps while the camera flies back to the origin
    if (cam->anim && cam->anim->ok()) {
        g_blockWarps = true;
        cam->anim->setCallbackOnEnd([](Hyprutils::Memory::CWeakPointer<Hyprutils::Animation::CBaseAnimatedVariable>) { g_blockWarps = false; });
    }

    animateCameraTo(ws, Vector2D{});
}

void CCanvasPlugin::followCursorTo(PHLWINDOW w) {
    // Called when focus switches to a window: center it on its monitor, animated.
    if (!m_enabled || !w || !w->m_workspace || !w->m_workspace->space())
        return;

    const auto ws = w->m_workspace;
    const auto MON = ws->m_monitor.lock();
    if (!MON)
        return;

    const CBox box = w->layoutTarget()->position();

    const auto cam = cameraFor(ws, false);
    // Canvas coords: the window's position WITHOUT the current camera shift.
    // Using screen coords here would make the goal "run away" as the camera moves
    // (window rides along with the camera), causing a chase loop.
    const Vector2D camOffset = cam ? cam->offset : Vector2D{};
    const double   wCenterX  = box.x + box.width / 2.0 - camOffset.x;
    const double   wCenterY  = box.y + box.height / 2.0 - camOffset.y;

    // center the window on the monitor: the camera offset that puts the window's
    // canvas-center at the monitor's center.
    Vector2D newOffset;
    newOffset.x = (MON->m_position.x + MON->m_size.x / 2.0) - wCenterX;
    newOffset.y = (MON->m_position.y + MON->m_size.y / 2.0) - wCenterY;

    if (cam && newOffset == cam->offset)
        return;

    LOG(Log::DEBUG, "[infinite-canvas] followCursorTo: camera -> {},{}", newOffset.x, newOffset.y);

    // Remember the window we are centering on: when the camera arrives, warp the cursor
    // onto the window's center (by then the window is on-screen). Hyprland's own focus-warp
    // happens immediately, while the window may still be off-screen — that's why the
    // cursor "flew away" before.
    const PHLWINDOWREF targetWindow = w;
    if (cam && cam->anim && cam->anim->ok()) {
        // Arm the warp gate for the whole flight: Hyprland's focus switch warps the
        // cursor onto the window's current (off-screen) position right after this event,
        // which gets clamped to the monitor edge — the "cursor flying away" effect.
        // While armed, non-forced warps are swallowed; disarmed on arrival, where the
        // end-callback warps the cursor to the window's center (forced, so it passes).
        g_blockWarps = true;
        cam->anim->setCallbackOnEnd([this, targetWindow, wsRef = cam->ws](Hyprutils::Memory::CWeakPointer<Hyprutils::Animation::CBaseAnimatedVariable>) {
            g_blockWarps = false;
            const auto W = targetWindow.lock();
            if (!W || !m_enabled)
                return;
            if (g_layoutManager->dragController()->target())
                return;
            // warp the cursor to the window center (it is centered on the monitor now)
            const CBox     box2 = W->layoutTarget()->position();
            const Vector2D center{box2.x + box2.width / 2.0, box2.y + box2.height / 2.0};
            Pointer::pointerController()->warpTo(center, true);
        });
    }

    // Hyprland's focus handler warps the cursor onto the window's CURRENT (off-screen)
    // position right after this event; PointerManager clamps that onto the monitor edge,
    // which looks like the cursor "flying away" while the camera is still traveling.
    // Instead of fighting the warp after the fact, we block non-forced warps while our
    // camera animation is running (see the m_warpBlocker hook). The end-callback above
    // puts the cursor onto the window's center once the camera has arrived.
    // Nothing to do here — the hook handles it.

    animateCameraTo(ws, newOffset);
}

bool CCanvasPlugin::enabled() const {
    return m_enabled;
}

// ----------------------------------------------------------------------------------------------- //
// canvas core
// ----------------------------------------------------------------------------------------------- //

Vector2D CCanvasPlugin::mousePos() {
    return Pointer::mgr()->position();
}

PHLMONITOR CCanvasPlugin::monitorAt(const Vector2D& pos) {
    return State::monitorState()->query().vec(pos).run();
}

PHLWORKSPACE CCanvasPlugin::workspaceForMonitor(PHLMONITOR mon) {
    if (!mon || !mon->m_activeWorkspace)
        return nullptr;
    return mon->m_activeWorkspace;
}

void CCanvasPlugin::setupNewWindowListener() {
    m_newWindowListener = Event::bus()->m_events.window.openLate.listen([this](PHLWINDOW window) {
        if (!m_enabled || !window || !window->mapped())
            return;
        if (window->isFloating())
            return;
        // no need to remember anything here: disable() tiles back everything that is
        // floating and not in m_wasFloatingBefore, which covers new windows too.
        if (const auto R = Config::Actions::floatWindow(Config::Actions::TOGGLE_ACTION_ENABLE, window); !R)
            LOG(Log::WARN, "[infinite-canvas] failed to float new window: {}", R.error().message);
    });
}

void CCanvasPlugin::registerFloatAllRule() {
    if (m_floatAllRule) {
        // still re-apply to currently mapped windows (config may have reloaded)
        for (const auto& w : Desktop::windowState()->windows()) {
            if (!w->mapped() || w->isFloating())
                continue;
            w->m_ruleApplicator->readStaticRules();
            if (w->m_ruleApplicator->static_.floating.value_or(false))
                if (const auto R = Config::Actions::floatWindow(Config::Actions::TOGGLE_ACTION_ENABLE, w); !R)
                    LOG(Log::WARN, "[infinite-canvas] failed to float window: {}", R.error().message);
        }
        return;
    }

    auto rule      = makeShared<Desktop::Rule::CWindowRule>("infinite-canvas-float-all");
    m_floatAllRule = rule;
    // match everything that is not already floating.
    rule->registerMatch(Desktop::Rule::RULE_PROP_FLOATING, "false");
    if (const auto R = rule->addEffect(Desktop::Rule::WINDOW_RULE_EFFECT_FLOAT, "true"); !R)
        LOG(Log::ERR, "[infinite-canvas] failed to add float effect: {}", R.error());

    Desktop::Rule::ruleEngine()->registerRule(rule);

    // NOTE: deliberately NOT re-reading static rules here: enable() floats existing
    // windows itself. The rule will only take effect for windows that map later.
}

void CCanvasPlugin::unregisterFloatAllRule() {
    if (!m_floatAllRule)
        return;
    Desktop::Rule::ruleEngine()->unregisterRule(m_floatAllRule);
    m_floatAllRule.reset();
}

bool CCanvasPlugin::windowOnCanvas(PHLWINDOW w, PHLWORKSPACE ws) {
    // fullscreen windows, pinned windows and special-workspace windows are left alone:
    // they are not part of the pan-able canvas.
    if (!w || !w->mapped() || !w->isFloating())
        return false;
    if (Fullscreen::controller()->isFullscreen(w))
        return false;
    if (w->m_state & Desktop::View::WINDOW_STATE_PINNED)
        return false;
    if (w->onSpecialWorkspace())
        return false;
    if (w->m_workspace != ws)
        return false;
    return true;
}

void CCanvasPlugin::panWorkspace(PHLWORKSPACE ws, const Vector2D& delta, bool force) {
    // immediate (non-animated) camera move by delta. Used for mouse-drag panning:
    // the user's hand is the animation.
    if (!ws || !ws->space() || (delta == Vector2D{} && !force))
        return;

    const auto cam = cameraFor(ws);
    if (!cam)
        return;

    LOG(Log::DEBUG, "[infinite-canvas] panWorkspace {} delta {},{}", ws->addressableName(), delta.x, delta.y);

    applyCameraOffset(ws, cam->offset + delta);
}

CCanvasPlugin::SCamera* CCanvasPlugin::cameraFor(PHLWORKSPACE ws, bool createIfMissing) {
    if (const auto it = m_cameras.find(ws); it != m_cameras.end())
        return it->second.get();

    if (!createIfMissing)
        return nullptr;

    auto       cam   = makeUnique<SCamera>();
    SCamera*   raw   = cam.get();
    raw->offset      = Vector2D{};
    raw->ws          = ws;
    ensureAnimation(*raw);
    m_cameras.emplace(ws, std::move(cam));
    return raw;
}

void CCanvasPlugin::ensureAnimation(SCamera& cam) {
    // create the animated camera variable registered in Hyprland's animation manager,
    // configured from the "infinitecanvas" node of the global animation tree (so the
    // user can tune it with hl.animation({ leaf = "infinitecanvas", ... })).
    // NOTE: the animation tree is fully rebuilt on every config reload
    // (CAnimationTreeController::reset()), so we re-resolve the config right before
    // every animation start (see animateCameraTo) instead of caching the SP<> here.
    auto config = Config::animationTree()->getAnimationPropertyConfig("infinitecanvas");
    Animation::mgr()->createAnimation(Vector2D{}, cam.anim, config, AVARDAMAGE_NONE);

    cam.anim->setUpdateCallback([this, wsRef = cam.ws](Hyprutils::Memory::CWeakPointer<Hyprutils::Animation::CBaseAnimatedVariable> self) {
        const auto ws = wsRef.lock();
        if (!ws || !m_enabled)
            return;

        const auto it = m_cameras.find(ws);
        if (it == m_cameras.end() || !it->second->anim->isBeingAnimated())
            return;

        // the animvar's value is the desired camera offset; move towards it.
        const Vector2D target  = it->second->anim->value();
        const Vector2D current = it->second->offset;
        const Vector2D delta   = target - current;
        if (delta == Vector2D{})
            return;
        applyCameraOffset(ws, current + delta);
    });
}

void CCanvasPlugin::animateCameraTo(PHLWORKSPACE ws, const Vector2D& newOffset) {
    const auto cam = cameraFor(ws);
    if (!cam)
        return;

    if (!cam->anim->ok()) {
        applyCameraOffset(ws, newOffset);
        return;
    }

    if (newOffset == cam->offset) {
        cam->anim->warp();
        return;
    }

    // the animation tree is rebuilt on every config reload: resolve the config fresh
    // (and make sure our node exists again) before each animation start.
    if (!Config::animationTree()->nodeExists("infinitecanvas"))
        Config::animationTree()->m_animationTree.createNode("infinitecanvas", "global");
    if (auto cfg = Config::animationTree()->getAnimationPropertyConfig("infinitecanvas"))
        cam->anim->setConfig(cfg);

    *cam->anim = newOffset; // start animating towards it
    LOG(Log::DEBUG, "[infinite-canvas] animateCameraTo {} -> {},{}", ws->addressableName(), newOffset.x, newOffset.y);
}

void CCanvasPlugin::applyCameraOffset(PHLWORKSPACE ws, const Vector2D& newOffset) {
    // move every canvas window so that the camera lands on newOffset.
    const auto it = m_cameras.find(ws);
    if (it == m_cameras.end())
        return;
    SCamera& cam = *it->second;

    Vector2D delta = newOffset - cam.offset;
    if (delta == Vector2D{})
        return;

    // fractional accumulation: ITarget::setPositionGlobal rounds positions, which would
    // drop the sub-pixel part of small spring steps and make the motion stutter in
    // whole-pixel jumps. Track the fractional remainder and carry it over.
    Vector2D applied = delta + cam.roundRemainder;
    Vector2D whole{std::floor(applied.x), std::floor(applied.y)};
    cam.roundRemainder = applied - whole;
    delta = whole;
    if (delta == Vector2D{})
        return;

    cam.offset = newOffset;
    if (newOffset == Vector2D{}) {
        // camera back at the origin: drop the bookkeeping
        if (cam.anim->isBeingAnimated())
            cam.anim->warp();
        cam.roundRemainder = Vector2D{};
    }

    for (const auto& t : ws->space()->targets()) {
        const auto TARGET = t.lock();
        if (!TARGET || !TARGET->window() || !windowOnCanvas(TARGET->window(), ws))
            continue;

        const CBox box = TARGET->position();
        const auto W   = TARGET->window();
        g_pHyprRenderer->damageWindow(W);
        TARGET->setPositionGlobal(CBox{box.pos() + delta, box.size()}, Layout::TARGET_UPDATE_NO_CLIENT_CONFIGURE);
        W->finishAnimation();
        g_pHyprRenderer->damageWindow(W);
    }

    if (newOffset == Vector2D{})
        m_cameras.erase(it);

    // damage everything on the monitor so no window leaves ghosts behind.
    if (const auto MON = ws->m_monitor.lock(); MON) {
        g_pHyprRenderer->damageMonitor(MON);
        MON->m_forceFullFrames = 2;
        MON->scheduleFrame();
    }
}

Vector2D CCanvasPlugin::clampCameraToWindows(PHLWORKSPACE ws, const Vector2D& rawDelta) {
    // Don't let the user scroll into fully empty space: only pan as far as there are
    // windows to see (plus a configurable margin).
    if (!ws || !ws->space())
        return rawDelta;

    if (!g_config || !g_config->clampPanning->value())
        return rawDelta;

    const auto MON = ws->m_monitor.lock();
    if (!MON)
        return rawDelta;

    const Vector2D offset = [&]() {
        const auto it = m_cameras.find(ws);
        return it != m_cameras.end() ? it->second->offset : Vector2D{};
    }();
    const CBox     monBox = MON->logicalBox();
    const double   MARGIN = monBox.width * static_cast<double>(g_config->edgeMargin->value());

    double minX = std::numeric_limits<double>::max(), minY = std::numeric_limits<double>::max();
    double maxX = std::numeric_limits<double>::lowest(), maxY = std::numeric_limits<double>::lowest();
    bool   any  = false;

    for (const auto& t : ws->space()->targets()) {
        const auto TARGET = t.lock();
        if (!TARGET || !TARGET->window() || !windowOnCanvas(TARGET->window(), ws))
            continue;

        const CBox box = TARGET->position();
        // canvas coords = screen coords - offset
        const double x0 = box.x - offset.x, y0 = box.y - offset.y;
        minX = std::min(minX, x0);
        minY = std::min(minY, y0);
        maxX = std::max(maxX, x0 + box.width);
        maxY = std::max(maxY, y0 + box.height);
        any  = true;
    }

    if (!any)
        return rawDelta;

    // The viewport (in canvas coords) is [monBox.pos() - newOffset, + monBox.size()].
    // We require: viewport intersects [min - MARGIN, max + MARGIN] on each axis.
    //   viewport.x + viewport.w >= minX - MARGIN   =>  monX - offX + monW >= minX - M
    //   =>  offX <= monX + monW - minX + M
    //   viewport.x <= maxX + MARGIN                =>  monX - offX <= maxX + M
    //   =>  offX >= monX - maxX - M
    const double maxOffX = monBox.x + monBox.width - minX + MARGIN;  // highest allowed offset.x
    const double minOffX = monBox.x - maxX - MARGIN;                 // lowest allowed offset.x
    const double maxOffY = monBox.y + monBox.height - minY + MARGIN;
    const double minOffY = monBox.y - maxY - MARGIN;

    Vector2D newOffset = offset + rawDelta;
    // if the allowed range is empty (content+2*margin narrower than viewport), the
    // content is fully visible with room to spare: allow free movement in that axis.
    if (minOffX <= maxOffX)
        newOffset.x = std::clamp(newOffset.x, minOffX, maxOffX);

    if (minOffY <= maxOffY)
        newOffset.y = std::clamp(newOffset.y, minOffY, maxOffY);

    return newOffset - offset;
}

// ----------------------------------------------------------------------------------------------- //
// panning input
// ----------------------------------------------------------------------------------------------- //

bool CCanvasPlugin::isPanning() const {
    return m_panning;
}

void CCanvasPlugin::beginPan(PHLWORKSPACE ws) {
    m_panning         = true;
    m_pannedWorkspace = ws;
    m_lastMouse       = mousePos();
    LOG(Log::DEBUG, "[infinite-canvas] beginPan ws={}", ws ? ws->addressableName() : "null");
    Pointer::Cursor::overrideController->setOverride("grabbing", Pointer::Cursor::CURSOR_OVERRIDE_SPECIAL_ACTION);
}

void CCanvasPlugin::endPan() {
    if (!m_panning)
        return;
    m_panning = false;
    m_pannedWorkspace.reset();
    Pointer::Cursor::overrideController->unsetOverride(Pointer::Cursor::CURSOR_OVERRIDE_SPECIAL_ACTION);
}

void CCanvasPlugin::hoverUnfocus(const Vector2D& pos) {
    // only react once per pointer position change; called from onMouseMove
    if (pos == m_lastHoverPos)
        return;
    m_lastHoverPos = pos;

    // a drag is in progress (window move/resize): do not fight it
    if (g_layoutManager->dragController()->target())
        return;

    const auto MON = monitorAt(pos);
    if (!MON)
        return;

    // any window under the cursor (including popups via hit-test)?
    const auto WINDOW = Desktop::viewState()->hitTest().windowAt(pos, Desktop::View::RESERVED_EXTENTS | Desktop::View::INPUT_EXTENTS | Desktop::View::ALLOW_FLOATING);
    if (WINDOW)
        return;

    // any interactive layer surface under the cursor (bar, launcher, overlay)?
    // check top+overlay layers the same way Hyprland's mouseMoveUnified does.
    for (const auto layer : {ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, ZWLR_LAYER_SHELL_V1_LAYER_TOP}) {
        PHLLS    ls;
        Vector2D coords;
        const auto SURF = Desktop::viewState()->hitTest().layerSurfaceAt(pos, &MON->m_layerSurfaceLayers[layer], &coords, &ls);
        if (SURF)
            return;
    }

    // empty canvas: drop the focus
    const auto FOCUSED = Desktop::focusState()->window();
    if (FOCUSED)
        Desktop::focusState()->rawWindowFocus(nullptr, Desktop::FOCUS_REASON_FFM);
}

bool CCanvasPlugin::modsStillHeld() {
    const auto MODS = g_pInputManager->getModsFromAllKBs();
    // mirror the check from onMouseButton: SHIFT + SUPER(META/MOD3/ALT-pair), no CTRL/CAPS
    const bool SHIFT_DOWN = static_cast<bool>(MODS & Input::HL_MODIFIER_SHIFT);
    const bool CTRL_DOWN  = static_cast<bool>(MODS & Input::HL_MODIFIER_CTRL);
    const bool CAPS_DOWN  = static_cast<bool>(MODS & Input::HL_MODIFIER_CAPS);
    const bool SUPER_DOWN = static_cast<bool>(MODS & Input::HL_MODIFIER_META) || static_cast<bool>(MODS & Input::HL_MODIFIER_MOD3) ||
                            (static_cast<bool>(MODS & Input::HL_MODIFIER_ALT) &&
                             (static_cast<bool>(MODS & Input::HL_MODIFIER_META) || static_cast<bool>(MODS & Input::HL_MODIFIER_MOD3)));
    return SHIFT_DOWN && SUPER_DOWN && !CTRL_DOWN && !CAPS_DOWN;
}

void CCanvasPlugin::onMouseMove(const Vector2D& pos) {
    if (!m_panning || !m_enabled) {
        // Hover-unfocus: when the mouse wanders over the empty canvas (no window, no
        // layer surface like a bar or launcher underneath), drop the keyboard focus.
        // Hyprland itself keeps the last window focused when the pointer leaves it.
        if (m_enabled)
            hoverUnfocus(pos);
        return;
    }

    // If the user released the modifiers while panning, end it: otherwise the canvas
    // would keep following the mouse with nothing held down. (We deliberately do NOT
    // check hasHeldButtons() here: we cancel the button events, so Hyprland's own
    // held-buttons list is empty for our grabs.)
    if (!modsStillHeld()) {
        LOG(Log::DEBUG, "[infinite-canvas] pan ended: modifiers released");
        endPan();
        return;
    }

    const auto WS = m_pannedWorkspace.lock();
    if (!WS) {
        endPan();
        return;
    }

    Vector2D delta = pos - m_lastMouse;
    m_lastMouse    = pos;

    if (delta == Vector2D{})
        return;

    delta = clampCameraToWindows(WS, delta);
    if (delta == Vector2D{})
        return;

    // during a manual drag the camera tracks the mouse 1:1: kill any running camera
    // animation so it doesn't fight the hand (this was the "inertia" feeling).
    if (const auto it = m_cameras.find(WS); it != m_cameras.end() && it->second->anim && it->second->anim->isBeingAnimated())
        it->second->anim->warp(false, false);

    panWorkspace(WS, delta);
}

void CCanvasPlugin::onMouseButton(const IPointer::SButtonEvent& e, Event::SCallbackInfo& info) {
    if (!m_enabled)
        return;

    LOG(Log::DEBUG, "[infinite-canvas] mouse button {} state {} mods {:x}", e.button, sc<int>(e.state), sc<unsigned long>(g_pInputManager->getModsFromAllKBs().value()));

    // we only care about the left mouse button.
    if (e.button != BTN_LEFT)
        return;

    const auto MODS = g_pInputManager->getModsFromAllKBs();

    // "SUPER" as reported by xkb for this user is ALT|MOD3 (observed empirically:
    // mods 40 for SUPER held, mods 41 for SUPER+SHIFT). The bind system resolves SUPER
    // differently, so instead of hardcoding HL_MODIFIER_META we accept any of
    // META / MOD3 / ALT as the "main" modifier, but plain ALT (without META or MOD3)
    // is NOT accepted: plain Alt+Shift is the keyboard layout switch (grp:alt_shift_toggle)
    // and must keep working.
    const auto SHIFT_DOWN = (MODS & Input::HL_MODIFIER_SHIFT);
    const auto CTRL_DOWN  = (MODS & Input::HL_MODIFIER_CTRL);
    const auto CAPS_DOWN  = (MODS & Input::HL_MODIFIER_CAPS);
    const bool SUPER_DOWN = (MODS & Input::HL_MODIFIER_META) || (MODS & Input::HL_MODIFIER_MOD3) ||
                            ((MODS & Input::HL_MODIFIER_ALT) && ((MODS & Input::HL_MODIFIER_META) || (MODS & Input::HL_MODIFIER_MOD3)));

    const bool SUPERSHIFT = SHIFT_DOWN && SUPER_DOWN && !CTRL_DOWN && !CAPS_DOWN;

    LOG(Log::DEBUG, "[infinite-canvas] btn {} SUPERSHIFT={} SUPER_DOWN={} mods {:x}", e.button, SUPERSHIFT, SUPER_DOWN, sc<unsigned long>(MODS.value()));

    if (!SUPERSHIFT)
        return;

    if (e.state == WL_POINTER_BUTTON_STATE_PRESSED) {
        // a window drag in progress? end it first, the canvas grab takes priority.
        if (g_layoutManager->dragController()->target())
            g_layoutManager->endDragTarget();

        const auto WS = workspaceForMonitor(monitorAt(mousePos()));
        if (!WS)
            return;

        beginPan(WS);
        // swallow the event: it must not reach clients, focus a window or start a drag.
        info.cancelled = true;
    } else if (e.state == WL_POINTER_BUTTON_STATE_RELEASED) {
        if (m_panning) {
            endPan();
            info.cancelled = true;
        }
    }
}

void CCanvasPlugin::setupWarpGate() {
    if (m_warpHook)
        return;

    const auto MATCHES = HyprlandAPI::findFunctionsByName(m_handle, "_ZNK7Pointer18CPointerController6warpToERKN9Hyprutils4Math8Vector2DEb");
    if (MATCHES.empty()) {
        LOG(Log::ERR, "[infinite-canvas] warp gate: function not found");
        return;
    }

    g_origWarpTo = rc<WarpToFn>(MATCHES[0].address);
    m_warpHook   = HyprlandAPI::createFunctionHook(m_handle, MATCHES[0].address, rc<const void*>(hookedWarpTo));
    if (!m_warpHook || !m_warpHook->hook()) {
        LOG(Log::ERR, "[infinite-canvas] warp gate: hook failed");
        m_warpHook = nullptr;
        g_origWarpTo = nullptr;
        return;
    }
    LOG(Log::INFO, "[infinite-canvas] warp gate installed (passive)");
}

void CCanvasPlugin::teardownWarpGate() {
    if (!m_warpHook)
        return;
    g_blockWarps = false;
    m_warpHook->unhook();
    HyprlandAPI::removeFunctionHook(m_handle, m_warpHook);
    m_warpHook = nullptr;
    g_origWarpTo = nullptr;
}

void CCanvasPlugin::setupInputListeners() {
    LOG(Log::DEBUG, "[infinite-canvas] setupInputListeners: bus={}", rc<uintptr_t>(Event::bus().get()));
    m_buttonListener = Event::bus()->m_events.input.mouse.button.listen([this](IPointer::SButtonEvent e, Event::SCallbackInfo& info) {
        LOG(Log::DEBUG, "[infinite-canvas] BUTTON listener fired: btn {} state {}", e.button, sc<int>(e.state));
        onMouseButton(e, info);
    });
    m_moveListener   = Event::bus()->m_events.input.mouse.move.listen([this](Vector2D pos, Event::SCallbackInfo&) { onMouseMove(pos); });
    m_focusListener  = Event::bus()->m_events.window.active.listen([this](PHLWINDOW window, Desktop::eFocusReason reason) {
        // Only react to explicit focus switches (binds / dispatchers like cycleNext,
        // focusWindow, movefocus): those warp the cursor to the target window and the
        // user expects the camera to follow. Everything else (clicks, FFM, internal
        // DESKTOP_STATE_CHANGE which fires on every drag) must NOT move the camera.
        if (!m_enabled || !window)
            return;
        const bool isUserFocusSwitch = reason == Desktop::FOCUS_REASON_KEYBIND || reason == Desktop::FOCUS_REASON_SWITCH_TO_WINDOW_HARD ||
                                       reason == Desktop::FOCUS_REASON_SWITCH_TO_WINDOW_SOFT || reason == Desktop::FOCUS_REASON_DISPATCH_FOCUSWINDOW;
        if (!isUserFocusSwitch)
            return;
        // center the target window on its monitor, once per focus switch
        followCursorTo(window);
    });
    m_reloadListener = Event::bus()->m_events.config.reloaded.listen([this] {
        // the animation tree was rebuilt by the reload: our node is gone, re-create it.
        // NOTE: create-only! If the user's config has hl.animation({ leaf = "infinitecanvas" }),
        // the parse already configured it (this works from the 2nd reload on, since the
        // leaf only exists after our first createNode); overwriting it here would clobber
        // the user's settings. registerAnimationNode()'s setConfigForNode is only used at
        // plugin init, when the user's line could not have run yet.
        if (!Config::animationTree()->nodeExists("infinitecanvas"))
            Config::animationTree()->m_animationTree.createNode("infinitecanvas", "global");

        if (!m_enabled)
            return;
        // the reload wiped our rule (and the user's binds); re-add ours.
        LOG(Log::INFO, "[infinite-canvas] config reloaded, re-registering float-all rule");
        registerFloatAllRule();
        // float anything that is tiled right now (windows may have mapped during the reload).
        for (const auto& w : Desktop::windowState()->windows()) {
            if (!w->mapped() || w->isFloating())
                continue;
            if (const auto R = Config::Actions::floatWindow(Config::Actions::TOGGLE_ACTION_ENABLE, w); !R)
                LOG(Log::WARN, "[infinite-canvas] failed to float window: {}", R.error().message);
        }
    });
}

void CCanvasPlugin::teardownInputListeners() {
    m_buttonListener.reset();
    m_moveListener.reset();
    m_focusListener.reset();
    m_reloadListener.reset();
}

void CCanvasPlugin::notify(const std::string& text, eIcons icon) {
    Notification::overlay()->addNotification(text, CHyprColor(0.f, 0.f, 0.f, 0.f), 2500.f, icon);
}

} // namespace InfiniteCanvas
