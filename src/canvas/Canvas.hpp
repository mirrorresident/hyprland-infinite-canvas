#pragma once

#include "../includes.hpp"

namespace InfiniteCanvas {

    // Self-liveness for escape-lambdas: lambdas that escape into Hyprland-owned
    // structures (doLater queue, animation callbacks) capture a CWeakPointer to the
    // plugin and check liveness before touching it. Without this, `plugin unload`
    // destroys the plugin object while a queued/cached lambda still holds a raw
    // `this` — use-after-free → compositor abort (verified by crash at plugin unload).
    class CCanvasPlugin {
      public:
        CCanvasPlugin(HANDLE handle);
        ~CCanvasPlugin();

        void        enable();
        void        disable(bool onUnload = false);
        void        toggle();
        bool        enabled() const;

        void        setupInputListeners();
        void        teardownInputListeners();

        // actions (also exposed via hl.plugin.infinitecanvas.*)
        void        resetCamera();
        void        followCursorTo(PHLWINDOW w);

        bool        isPanning() const;

        HANDLE      handle() const {
            return m_handle;
        }

      public:
        // self-liveness handle for escape-lambdas; set by main.cpp right after
        // makeShared, cleared FIRST in PLUGIN_EXIT (see Canvas.cpp destructor).
        SP<CCanvasPlugin>                    m_self;
        std::atomic<bool>                    m_destroyed{false};

      private:
        // input handling
        void        onMouseMove(const Vector2D& pos);
        void        onMouseButton(const IPointer::SButtonEvent& e, Event::SCallbackInfo& info);

        // canvas state
        void        beginPan(PHLWORKSPACE ws);
        void        endPan();
        void        panWorkspace(PHLWORKSPACE ws, const Vector2D& delta, bool force = false);
        Vector2D    clampCameraToWindows(PHLWORKSPACE ws, const Vector2D& rawDelta);
        bool        windowOnCanvas(PHLWINDOW w, PHLWORKSPACE ws);

        // helpers
        bool        modsStillHeld();
        void        hoverUnfocus(const Vector2D& pos);
        Vector2D    mousePos();
        PHLMONITOR  monitorAt(const Vector2D& pos);
        PHLWORKSPACE workspaceForMonitor(PHLMONITOR mon);

        // floating
        void        registerFloatAllRule();
        void        unregisterFloatAllRule();
        void        setupNewWindowListener();
        void        onNewWindow(PHLWINDOW window);

        void        notify(const std::string& text, eIcons icon);

        HANDLE                               m_handle  = nullptr;
        bool                                 m_enabled = false;

        // remembered state
        std::unordered_set<PHLWINDOWREF>     m_wasFloatingBefore;

        // per-workspace canvas camera offset (canvas content is translated by this).
        // PHLWORKSPACEREF-keyed; the animated variant of the camera is stored per entry.
        struct SCamera {
            Vector2D                        offset;   // current camera offset
            Vector2D                        roundRemainder; // sub-pixel carry for setPositionGlobal rounding
            PHLANIMVAR<Vector2D>            anim;     // animated camera position (screen coords of the camera origin)
            PHLWORKSPACEREF                 ws;
        };
        std::unordered_map<PHLWORKSPACEREF, UP<SCamera>> m_cameras;

        SCamera*   cameraFor(PHLWORKSPACE ws, bool createIfMissing = true);
        Vector2D   camOffsetFor(PHLWORKSPACE ws) const;
        void       ensureAnimation(SCamera& cam);
        void       animateCameraTo(PHLWORKSPACE ws, const Vector2D& newOffset);
        // warpWindows: snap window position animations (camera-anim path) vs keep
        // them springing (pan-drag path); see the .cpp for the full rationale.
        void       applyCameraOffset(PHLWORKSPACE ws, const Vector2D& newOffset, bool warpWindows);

        // panning state
        bool                                 m_panning    = false;
        Vector2D                             m_lastMouse  = {};
        Vector2D                             m_lastHoverPos = {};
        PHLWORKSPACEREF                      m_pannedWorkspace;

        // window rule
        SP<Desktop::Rule::CWindowRule>       m_floatAllRule;

        // listeners (they unregister when the CHyprSignalListener is destroyed/reset)
        CHyprSignalListener                  m_buttonListener;
        CHyprSignalListener                  m_moveListener;
        CHyprSignalListener                  m_focusListener;
        CHyprSignalListener                  m_reloadListener;
        CHyprSignalListener                  m_reloadedListener;
        CHyprSignalListener                  m_newWindowListener;

        // window dragging (SUPER+LMB): we swallow the button and move the window
        // ourselves so it rides its own animated position (spring from the "windows"
        // animation node) instead of Hyprland's instant drag.
        bool                                 m_windowDragging      = false;
        PHLWINDOWREF                         m_draggedWindow;
        Vector2D                             m_dragHotspot         = {}; // mouse pos relative to window pos at drag start

        void        beginWindowDrag(PHLWINDOW w, const Vector2D& pos);
        void        endWindowDrag();
        void        moveDraggedWindow(const Vector2D& pos);
    };
}
