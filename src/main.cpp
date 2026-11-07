#include "includes.hpp"
#include "canvas/Canvas.hpp"
#include "canvas/Config.hpp"

namespace InfiniteCanvas {

void registerAnimationNode() {
    // create the plugin's leaf in the animation tree. The tree is rebuilt from scratch
    // on every config reload (AnimationTreeController::reset()), so this must be called
    // both at plugin init and after each config reload.
    //
    // Timing: hl.plugin.load runs AFTER the config was parsed (handlePluginLoads is at
    // the end of reload()), so hl.animation({ leaf = "infinitecanvas", ... }) in the
    // user's config errors out on the FIRST load (leaf doesn't exist yet) and only
    // works from the second reload on. Because of that the defaults below already use
    // the user's preferred spring style, and the config line is optional.
    if (!Config::animationTree()->nodeExists("infinitecanvas"))
        Config::animationTree()->m_animationTree.createNode("infinitecanvas", "global");
    // Default curve: easeOutCubic bezier (matches the user's config line). For
    // beziers, "speed" is a duration multiplier (higher = faster) — unlike springs,
    // where speed is ignored by the animation manager. See the user's config for
    // the curve definition (points 0.33,0 → 0.67,1).
    Config::animationTree()->setConfigForNode("infinitecanvas", true, 10.F, "spring:softBounce");
}

// ----------------------------------------------------------------------------------------------- //
// plugin-level state
// ----------------------------------------------------------------------------------------------- //

static SP<CCanvasPlugin> g_plugin = nullptr;
static CHyprSignalListener g_autoEnableOnce;

// ----------------------------------------------------------------------------------------------- //
// hyprctl command: hyprctl infinitecanvas [on|off|toggle|state]
// ----------------------------------------------------------------------------------------------- //

static IPC::Socket1::SResponse hyprctlInfiniteCanvas(const IPC::Socket1::SRequest& request) {
    if (!g_plugin)
        return "plugin not initialized";

    Hyprutils::String::CVarList2 vars(request.command, 0, ' ');

    const std::string op = vars.size() > 1 ? std::string{vars[1]} : "state";

    if (op == "on" || op == "enable")
        g_plugin->enable();
    else if (op == "off" || op == "disable")
        g_plugin->disable();
    else if (op == "toggle")
        g_plugin->toggle();
    else if (op != "state")
        return "unknown operation: " + op + " (expected on/off/toggle/state)";

    if (request.format == IPC::Socket1::FORMAT_JSON)
        return std::format("{{\"enabled\": {}}}", g_plugin->enabled() ? "true" : "false");
    return std::format("infinite canvas: {}", g_plugin->enabled() ? "enabled" : "disabled");
}

// ----------------------------------------------------------------------------------------------- //
// lua api: hl.plugin.infinitecanvas.{toggle,on,off,is_enabled,pan_reset}
// ----------------------------------------------------------------------------------------------- //

static CCanvasPlugin& luaPlugin() {
    return *g_plugin;
}

static int luaResult(lua_State* L, const std::string& error = "") {
    if (error.empty()) {
        lua_pushboolean(L, true);
        return 1;
    }
    lua_pushboolean(L, false);
    lua_pushstring(L, error.c_str());
    return 2;
}

static int luaToggle(lua_State* L) {
    luaPlugin().toggle();
    return luaResult(L);
}

static int luaOn(lua_State* L) {
    luaPlugin().enable();
    return luaResult(L);
}

static int luaOff(lua_State* L) {
    luaPlugin().disable();
    return luaResult(L);
}

static int luaIsEnabled(lua_State* L) {
    lua_pushboolean(L, luaPlugin().enabled());
    return 1;
}

static int luaResetCamera(lua_State* L) {
    luaPlugin().resetCamera();
    return luaResult(L);
}

// ----------------------------------------------------------------------------------------------- //
// plugin entry points
// ----------------------------------------------------------------------------------------------- //

APICALL EXPORT std::string PLUGIN_API_VERSION() {
    return HYPRLAND_API_VERSION;
}

APICALL EXPORT PLUGIN_DESCRIPTION_INFO PLUGIN_INIT(HANDLE handle) {
    LOG(Log::DEBUG, "[infinite-canvas] pluginInit begin, handle {:x}", rc<uintptr_t>(handle));
    g_plugin = makeShared<CCanvasPlugin>(handle);
    // self-liveness handle for escape-lambdas (see Canvas.hpp): must be set right
    // after creation, cleared first thing in PLUGIN_EXIT.
    g_plugin->m_self = g_plugin;

    // register our node in Hyprland's animation tree so users can configure it with
    // hl.animation({ leaf = "infinitecanvas", ... }) just like any built-in animation.
    // It inherits from "global" by default. Must happen before the config (re)load that
    // follows plugin registration (hl.animation errors out on unknown leaves).
    // NOTE: the tree is rebuilt on every config reload, which drops our node; we
    // re-create it on-demand in animateCameraTo() and on config.reloaded.
    registerAnimationNode();

    registerConfigValues(handle);

    g_plugin->setupInputListeners();

    const auto CMD = IPC::Socket1::SCommand{
        .name    = "infinitecanvas",
        .match   = IPC::Socket1::COMMAND_MATCH_PREFIX,
        .handler = hyprctlInfiniteCanvas,
    };
    HyprlandAPI::registerHyprCtlCommand(handle, CMD);

    // Lua functions for the config.
    HyprlandAPI::addLuaFunction(handle, "infinitecanvas", "toggle", luaToggle);
    HyprlandAPI::addLuaFunction(handle, "infinitecanvas", "enable", luaOn);
    HyprlandAPI::addLuaFunction(handle, "infinitecanvas", "disable", luaOff);
    HyprlandAPI::addLuaFunction(handle, "infinitecanvas", "is_enabled", luaIsEnabled);
    HyprlandAPI::addLuaFunction(handle, "infinitecanvas", "reset_camera", luaResetCamera);

    // Start in the mode configured by the user (default: on).
    // IMPORTANT: do NOT use g_pEventLoopManager->doLater() here — the plugin system is
    // in the middle of loadPluginInternal() and calling doLater from pluginInit crashes
    // (verified by crash report). Instead we arm a one-shot listener on config.reloaded:
    // Hyprland always queues a config reload after loading a plugin, and by the time
    // that event fires the config manager has parsed our plugin values.
    g_autoEnableOnce = Event::bus()->m_events.config.reloaded.listen([]() {
        if (!g_plugin)
            return;
        // one-shot
        g_autoEnableOnce.reset();
        if (g_config && g_config->autoEnable->value())
            g_plugin->enable();
    });

    LOG(Log::INFO, "[infinite-canvas] loaded. hyprctl infinitecanvas / hl.plugin.infinitecanvas.toggle()");

    return {"infinite-canvas", "Infinite canvas desktop: everything floating, pan with SUPER+SHIFT+LMB (per-monitor, per-workspace camera).", "mirrorresident", "1.0.0"};
}

APICALL EXPORT void PLUGIN_EXIT() {
    // FIRST: break the self-handle so any escaped lambda (doLater queue, animation
    // callbacks still registered in Hyprland's managers) fails its liveness check
    // instead of touching a dying object. Do this before any teardown.
    if (g_plugin) {
        g_plugin->m_self.reset();
        g_plugin->m_destroyed = true;
    }

    g_autoEnableOnce.reset();
    if (g_plugin) {
        g_plugin->teardownInputListeners();
        g_plugin.reset();
    }
    g_config.reset();
}

} // namespace InfiniteCanvas
