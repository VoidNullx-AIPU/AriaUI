// =============================================================================
// Main.qml — AriaUI
// =============================================================================
// Structure (top to bottom):
//   1.  Imports + ApplicationWindow
//   2.  App-wide state + helpers (byte formatters, path helpers, colour picks)
//   3.  Reusable components  (dialogs, buttons, labels, fields)
//   4.  Header bar           (logo · connection pill · speed · Add · Settings)
//   5.  Main content         (error banner · counts · download list)
//   6.  Download card delegate
//   7.  Add / Settings / File-Select dialogs
//   8.  Right-click context menu + confirm-delete dialog
//   9.  Signal handlers     (Connections to Python bridge)
//  10.  Floating error toast
//
// Design notes:
//   · No anchors on items that live inside a ColumnLayout / RowLayout — use
//     Layout.* instead. Qt warns loudly if you mix the two.
//   · All colours come from the Python `Theme` object (see ThemeBridge).
//     Every colour binding has a Behavior-on-colour for smooth mode switching.
//   · The ListView delegate is intentionally small. Bindings inside it are
//     limited to `model.*` and `Theme.*` so the delegate re-evaluates only
//     when the row or theme actually changes.
// =============================================================================

import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Basic as Basic      // plain TextField (no Material float label)
import QtQuick.Controls.Material
import QtQuick.Layouts
import QtQuick.Dialogs

ApplicationWindow {
    id: window
    width: 1000
    height: 720
    minimumWidth: 720
    minimumHeight: 520
    visible: true
    title: "AriaUI"

    // Material style is only used for the button/checkbox primitives.
    // All real colour logic lives in Theme.*
    Material.theme: Material.Dark
    Material.accent: Theme.accent

    // -----------------------------------------------------------------------
    // APP-WIDE STATE
    // -----------------------------------------------------------------------
    property bool   connected: false            // true when last poll succeeded
    property string connectionDetail: ""       // last connection error (if any)
    property var    pendingTorrent: null       // payload for the file-select dialog
    property string chosenFolder: ""           // folder picked in this session

    // -----------------------------------------------------------------------
    // ROOT BACKGROUND
    // -----------------------------------------------------------------------
    background: Rectangle {
        color: Theme.background
        Behavior on color { ColorAnimation { duration: Theme.animMs } }
    }

    // =======================================================================
    // HELPERS — formatting functions used by labels throughout the UI
    // =======================================================================
    function fmtBytes(b) {
        if (!b || b <= 0) return "0 B"
        const u = ["B", "KiB", "MiB", "GiB", "TiB"]
        let i = 0
        while (b >= 1024 && i < u.length - 1) { b /= 1024; i++ }
        return b.toFixed(1) + " " + u[i]
    }

    function fmtSpeed(bps) { return fmtBytes(bps) + "/s" }

    function fmtETA(s) {
        if (!s || s < 0 || !isFinite(s)) return "—"
        s = Math.floor(s)
        if (s < 60)     return s + "s"
        if (s < 3600)   return Math.floor(s / 60)        + "m " + (s % 60) + "s"
        if (s < 86400)  return Math.floor(s / 3600)      + "h "
                            + Math.floor((s % 3600) / 60) + "m"
        return Math.floor(s / 86400) + "d "
             + Math.floor((s % 86400) / 3600) + "h"
    }

    // Convert a file:// URL into a plain path so we can show it in labels.
    function fmtPath(p) {
        if (!p) return ""
        if (p.startsWith("file://")) return decodeURIComponent(p.substring(7))
        return p
    }

    // Return the accent / warning / success / danger colour for a status string.
    function statusColor(s) {
        if (s === "active")   return Theme.accent
        if (s === "paused")   return Theme.warning
        if (s === "waiting")  return Theme.warning
        if (s === "complete") return Theme.success
        if (s === "error")    return Theme.danger
        return Theme.textMuted
    }

    // =======================================================================
    // REUSABLE COMPONENTS
    // (declared here so they're visible to every section below)
    // =======================================================================

    // Card-style dialog: surface background, hairline border, dim overlay.
    component ThemedDialog: Dialog {
        modal: true
        padding: 0
        background: Rectangle {
            color: Theme.surface
            radius: Theme.radiusCard
            border.width: 1
            border.color: Theme.border
            Behavior on color        { ColorAnimation { duration: Theme.animMs } }
            Behavior on border.color { ColorAnimation { duration: Theme.animMs } }
        }
        Overlay.modal: Rectangle {
            color: Qt.rgba(0, 0, 0, Theme.isDark ? 0.55 : 0.35)
            Behavior on color { ColorAnimation { duration: Theme.animMs } }
        }
    }

    // Standard label that follows the theme's text colour.
    component ThemedLabel: Label {
        color: Theme.text
        Behavior on color { ColorAnimation { duration: Theme.animMs } }
    }

    // TextField without Material's floating label (avoids "ghost" placeholder).
    component ThemedField: Basic.TextField {
        color: Theme.text
        placeholderTextColor: Theme.textDim
        background: Rectangle {
            color: Theme.surfaceActive
            radius: Theme.radiusSmall
            border.width: 1
            border.color: parent.activeFocus ? Theme.accent : Theme.border
            Behavior on color        { ColorAnimation { duration: Theme.animMs } }
            Behavior on border.color { ColorAnimation { duration: Theme.animMs } }
        }
    }

    // Outlined pill-shaped button — used for secondary actions.
    component SecondaryButton: Button {
        implicitHeight: 34
        implicitWidth: Math.max(80, implicitContentWidth + 28)
        font.pixelSize: 12
        font.bold: true
        contentItem: Text {
            text: parent.text
            color: parent.hovered ? Theme.accent : Theme.text
            font: parent.font
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            Behavior on color { ColorAnimation { duration: Theme.animMs } }
        }
        background: Rectangle {
            radius: Theme.radiusSmall
            color: parent.hovered
                   ? Qt.rgba(Theme.accent.r, Theme.accent.g, Theme.accent.b, 0.1)
                   : "transparent"
            border.width: 1
            border.color: parent.hovered ? Theme.accent : Theme.border
            Behavior on border.color { ColorAnimation { duration: Theme.animMs } }
        }
    }

    // Filled accent button — used for primary actions.
    component PrimaryButton: Button {
        implicitHeight: 34
        implicitWidth: Math.max(90, implicitContentWidth + 28)
        font.bold: true
        font.pixelSize: 12
        contentItem: Text {
            text: parent.text
            color: "#FFFFFF"
            font: parent.font
            horizontalAlignment: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
        }
        background: Rectangle {
            radius: Theme.radiusSmall
            color: parent.hovered ? Theme.accentHover : Theme.accent
            Behavior on color { ColorAnimation { duration: Theme.animMs } }
        }
    }

    // =======================================================================
    // HEADER — 96px, flat, centered branding + right-side controls
    // =======================================================================
    Rectangle {
        id: header
        anchors { top: parent.top; left: parent.left; right: parent.right }
        height: 96
        color: Theme.background
        Behavior on color { ColorAnimation { duration: Theme.animMs } }

        // Bottom hairline
        Rectangle {
            anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
            height: 1
            color: Theme.border
            Behavior on color { ColorAnimation { duration: Theme.animMs } }
        }

        // ----- centered branding (title + connected pill) -----
        ColumnLayout {
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.horizontalCenterOffset: -40        // nudge left of dead-center
            anchors.top: parent.top
            anchors.topMargin: 14
            spacing: 6

            // "Aria" in text colour + "UI" in accent colour
            RowLayout {
                Layout.alignment: Qt.AlignHCenter
                spacing: 0
                Label {
                    text: "Aria"
                    font.pixelSize: 22
                    font.bold: true
                    color: Theme.text
                    Behavior on color { ColorAnimation { duration: Theme.animMs } }
                }
                Label {
                    text: "UI"
                    font.pixelSize: 22
                    font.bold: true
                    color: Theme.accent
                    Behavior on color { ColorAnimation { duration: Theme.animMs } }
                }
            }

            // Connection pill (green = connected, red = not connected)
            Rectangle {
                Layout.alignment: Qt.AlignHCenter
                radius: Theme.radiusPill
                color: window.connected
                       ? Qt.rgba(Theme.success.r, Theme.success.g, Theme.success.b, 0.15)
                       : Qt.rgba(Theme.danger.r,  Theme.danger.g,  Theme.danger.b,  0.15)
                implicitWidth: connRow.implicitWidth + 20
                implicitHeight: 22
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                RowLayout {
                    id: connRow
                    anchors.centerIn: parent
                    spacing: 6
                    Rectangle {
                        width: 6; height: 6; radius: 3
                        color: window.connected ? Theme.success : Theme.danger
                        Behavior on color { ColorAnimation { duration: Theme.animMs } }
                    }
                    Label {
                        text: window.connected ? "Connected" : "Not connected"
                        font.pixelSize: 11
                        font.bold: true
                        color: window.connected ? Theme.success : Theme.danger
                        Behavior on color { ColorAnimation { duration: Theme.animMs } }
                    }
                }
                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: settingsDialog.open()
                }
            }
        }

        // ----- right-side controls -----
        RowLayout {
            anchors {
                right: parent.right; rightMargin: 24
                verticalCenter: parent.verticalCenter
            }
            spacing: 12

            // Live total speed readout
            Label {
                id: globalSpeed
                text: "↓ " + window.fmtSpeed(0) + "   ↑ " + window.fmtSpeed(0)
                font.pixelSize: 12
                font.family: "DejaVu Sans Mono"
                color: Theme.textMuted
                Behavior on color { ColorAnimation { duration: Theme.animMs } }
            }

            // "+ Add" button
            Button {
                text: "+ Add"
                implicitHeight: 34
                implicitWidth: 90
                font.pixelSize: 12
                font.bold: true
                onClicked: addDialog.open()
                contentItem: Text {
                    text: parent.text
                    color: "#FFFFFF"
                    font: parent.font
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                }
                background: Rectangle {
                    radius: Theme.radiusSmall
                    color: parent.hovered ? Theme.accentHover : Theme.accent
                    Behavior on color { ColorAnimation { duration: Theme.animMs } }
                }
            }

            // Settings gear
            Button {
                text: "⚙"
                flat: true
                implicitWidth: 34
                implicitHeight: 34
                font.pixelSize: 16
                onClicked: settingsDialog.open()
                contentItem: Text {
                    text: parent.text
                    color: parent.hovered ? Theme.accent : Theme.textMuted
                    font: parent.font
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    Behavior on color { ColorAnimation { duration: Theme.animMs } }
                }
            }
        }
    }

    // =======================================================================
    // MAIN CONTENT — error banner, counts label, download list
    // =======================================================================
    ColumnLayout {
        id: mainContent
        anchors {
            top: header.bottom
            left: parent.left
            right: parent.right
            bottom: parent.bottom
            margins: 16
        }
        spacing: 10

        // --- error banner (only when not connected) ---
        Rectangle {
            visible: !window.connected
            Layout.fillWidth: true
            Layout.preferredHeight: 40
            color: Theme.danger
            radius: Theme.radiusSmall
            Behavior on color { ColorAnimation { duration: Theme.animMs } }

            Label {
                anchors.centerIn: parent
                text: "Connection error: " + window.connectionDetail
                color: "#FFFFFF"
                font.bold: true
                font.pixelSize: 12
                elide: Text.ElideRight
                width: parent.width - 24
                horizontalAlignment: Text.AlignHCenter
            }
        }

        // --- live counts (active · waiting · stopped) ---
        Label {
            id: countsLabel
            text: "0 active · 0 waiting · 0 stopped"
            font.pixelSize: 11
            font.family: "DejaVu Sans Mono"
            color: Theme.textMuted
            Behavior on color { ColorAnimation { duration: Theme.animMs } }
        }

        // --- download list ---
        ListView {
            id: listView
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            spacing: 10
            model: downloadModel
            boundsBehavior: Flickable.StopAtBounds
            cacheBuffer: 400          // keep ~400px of off-screen delegates alive

            // -------------------------------------------------------------
            // DELEGATE — one download card
            // -------------------------------------------------------------
            delegate: Item {
                id: rowRoot
                width: ListView.view.width
                height: 96

                // The card background (also the right-click target)
                Rectangle {
                    id: card
                    anchors.fill: parent
                    clip: true
                    radius: Theme.radiusCard
                    color: hoverArea.hovered ? Theme.surfaceHover : Theme.surface
                    border.width: 1
                    border.color: hoverArea.hovered ? Theme.borderHover : Theme.border
                    Behavior on color        { ColorAnimation { duration: Theme.animMs } }
                    Behavior on border.color { ColorAnimation { duration: Theme.animMs } }

                    // Hover state (mouse-over card = show row controls)
                    HoverHandler { id: hoverArea }

                    // Right-click anywhere on the card opens the actions menu.
                    // Only accepts right-click — left-clicks pass through to
                    // buttons in the row below (they sit on top in z-order).
                    MouseArea {
                        anchors.fill: parent
                        acceptedButtons: Qt.RightButton
                        onClicked: (mouse) => {
                            if (mouse.button === Qt.RightButton) {
                                rowActionsMenu.menuGid    = model.gid
                                rowActionsMenu.menuStatus = model.status
                                rowActionsMenu.menuDir    = model.dir
                                rowActionsMenu.popup()
                            }
                        }
                    }

                    // All row content sits above the MouseArea
                    ColumnLayout {
                        anchors { fill: parent; margins: 14 }
                        spacing: 8

                        // ---------- Row 1: name + status pill + controls ----------
                        RowLayout {
                            Layout.fillWidth: true
                            Layout.minimumWidth: 0
                            spacing: 8

                            // Torrent / file name — single line, elided
                            Label {
                                text: model.name || "Unknown"
                                font.pixelSize: 13
                                font.bold: true
                                color: Theme.text
                                elide: Text.ElideRight
                                wrapMode: Text.NoWrap
                                Layout.fillWidth: true
                                Layout.minimumWidth: 0
                                Behavior on color { ColorAnimation { duration: Theme.animMs } }
                            }

                            // Status pill (active / paused / complete / error …)
                            Rectangle {
                                radius: Theme.radiusPill
                                implicitWidth: statusPillLabel.implicitWidth + 16
                                implicitHeight: 20
                                color: Qt.rgba(
                                    window.statusColor(model.status).r,
                                    window.statusColor(model.status).g,
                                    window.statusColor(model.status).b,
                                    0.15)
                                Behavior on color { ColorAnimation { duration: Theme.animMs } }
                                Label {
                                    id: statusPillLabel
                                    anchors.centerIn: parent
                                    text: model.status
                                    font.pixelSize: 10
                                    font.bold: true
                                    color: window.statusColor(model.status)
                                    Behavior on color { ColorAnimation { duration: Theme.animMs } }
                                }
                            }

                            // Inline action buttons — appear on hover or for active rows
                            RowLayout {
                                spacing: 2
                                visible: hoverArea.hovered || model.status === "active"
                                opacity: visible ? 1 : 0
                                Behavior on opacity { NumberAnimation { duration: Theme.animMs } }

                                // Open folder
                                Button {
                                    flat: true
                                    implicitWidth: 28
                                    implicitHeight: 28
                                    onClicked: bridge.openFolder(model.dir)
                                    contentItem: Text {
                                        text: "◫"
                                        font.pixelSize: 13
                                        color: parent.hovered ? Theme.accent : Theme.textMuted
                                        horizontalAlignment: Text.AlignHCenter
                                        verticalAlignment: Text.AlignVCenter
                                        Behavior on color { ColorAnimation { duration: Theme.animMs } }
                                    }
                                    ToolTip.text: "Open folder"
                                    ToolTip.visible: hovered
                                    ToolTip.delay: 500
                                }

                                // Pause / Resume — only one icon, only when applicable.
                                //   visible only for: active, paused, waiting
                                //   hidden for:       complete, error, removed
                                Button {
                                    flat: true
                                    implicitWidth: 28
                                    implicitHeight: 28
                                    visible: model.status === "active"
                                          || model.status === "paused"
                                          || model.status === "waiting"
                                    onClicked: {
                                        if (model.status === "active")
                                            bridge.pause(model.gid)
                                        else
                                            bridge.resume(model.gid)
                                    }
                                    contentItem: Text {
                                        text: model.status === "active" ? "❚❚" : "▶"
                                        font.pixelSize: 12
                                        color: parent.hovered ? Theme.accent : Theme.textMuted
                                        horizontalAlignment: Text.AlignHCenter
                                        verticalAlignment: Text.AlignVCenter
                                        Behavior on color { ColorAnimation { duration: Theme.animMs } }
                                    }
                                    ToolTip.text: model.status === "active" ? "Pause" : "Resume"
                                    ToolTip.visible: hovered
                                    ToolTip.delay: 500
                                }

                                // Remove — always visible (while row controls shown)
                                Button {
                                    flat: true
                                    implicitWidth: 28
                                    implicitHeight: 28
                                    onClicked: bridge.remove(model.gid)
                                    contentItem: Text {
                                        text: "✕"
                                        font.pixelSize: 13
                                        color: parent.hovered ? Theme.danger : Theme.textMuted
                                        horizontalAlignment: Text.AlignHCenter
                                        verticalAlignment: Text.AlignVCenter
                                        Behavior on color { ColorAnimation { duration: Theme.animMs } }
                                    }
                                    ToolTip.text: "Remove"
                                    ToolTip.visible: hovered
                                    ToolTip.delay: 500
                                }
                            }
                        }

                        // ---------- Row 2: progress bar ----------
                        Rectangle {
                            Layout.fillWidth: true
                            height: 4
                            radius: 2
                            color: Theme.border
                            Behavior on color { ColorAnimation { duration: Theme.animMs } }

                            Rectangle {
                                width: parent.width * Math.max(0, Math.min(1, model.progress))
                                height: parent.height
                                radius: 2
                                color: window.statusColor(model.status)
                                Behavior on width {
                                    NumberAnimation {
                                        duration: 350
                                        easing.type: Easing.OutCubic
                                    }
                                }
                                Behavior on color { ColorAnimation { duration: Theme.animMs } }
                            }
                        }

                        // ---------- Row 3: speed · ETA · % · size · destination ----------
                        RowLayout {
                            Layout.fillWidth: true
                            Layout.minimumWidth: 0
                            spacing: 8

                            // speed · ETA
                            Label {
                                text: model.status === "active" && model.downloadSpeed > 0
                                      ? window.fmtSpeed(model.downloadSpeed)
                                        + "  ·  "
                                        + window.fmtETA(
                                            (model.totalLength - model.completedLength)
                                            / Math.max(1, model.downloadSpeed))
                                      : (model.status === "complete"
                                            ? "Complete"
                                            : "—")
                                font.pixelSize: 10
                                font.family: "DejaVu Sans Mono"
                                color: Theme.textMuted
                                elide: Text.ElideRight
                                wrapMode: Text.NoWrap
                                Layout.maximumWidth: 220
                                Behavior on color { ColorAnimation { duration: Theme.animMs } }
                            }

                            // %
                            Label {
                                text: Math.floor(model.progress * 100) + "%"
                                font.pixelSize: 10
                                font.bold: true
                                font.family: "DejaVu Sans Mono"
                                color: Theme.textMuted
                                Behavior on color { ColorAnimation { duration: Theme.animMs } }
                            }

                            // completed / total
                            Label {
                                text: window.fmtBytes(model.completedLength)
                                      + " / " + window.fmtBytes(model.totalLength)
                                font.pixelSize: 10
                                font.family: "DejaVu Sans Mono"
                                color: Theme.textDim
                                elide: Text.ElideRight
                                wrapMode: Text.NoWrap
                                Layout.maximumWidth: 180
                                Behavior on color { ColorAnimation { duration: Theme.animMs } }
                            }

                            Item { Layout.fillWidth: true; Layout.minimumWidth: 0 }

                            // destination badge (last path segment)
                            Rectangle {
                                radius: Theme.radiusPill
                                color: Theme.surfaceActive
                                implicitHeight: 18
                                implicitWidth: Math.min(destRow.implicitWidth + 12, 180)
                                clip: true
                                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                                RowLayout {
                                    id: destRow
                                    anchors.centerIn: parent
                                    spacing: 4
                                    Label {
                                        text: "📁"
                                        font.pixelSize: 10
                                        color: Theme.textDim
                                    }
                                    Label {
                                        text: {
                                            const p = model.dir || ""
                                            const parts = p.split("/").filter(x => x.length)
                                            return parts.length
                                                 ? parts[parts.length - 1]
                                                 : p
                                        }
                                        font.pixelSize: 10
                                        color: Theme.textDim
                                        elide: Text.ElideRight
                                        wrapMode: Text.NoWrap
                                        Layout.maximumWidth: 140
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // --- empty state (overlay on the ListView area) ---
        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true
            visible: listView.count === 0 && window.connected
            ColumnLayout {
                anchors.centerIn: parent
                spacing: 8
                Label {
                    text: "No downloads yet"
                    font.pixelSize: 16
                    font.bold: true
                    color: Theme.text
                    Layout.alignment: Qt.AlignHCenter
                    Behavior on color { ColorAnimation { duration: Theme.animMs } }
                }
                Label {
                    text: "Click + Add in the header to get started"
                    font.pixelSize: 12
                    color: Theme.textMuted
                    Layout.alignment: Qt.AlignHCenter
                    Behavior on color { ColorAnimation { duration: Theme.animMs } }
                }
            }
        }
    }

    // =======================================================================
    // ADD DOWNLOAD DIALOG
    // =======================================================================
    ThemedDialog {
        id: addDialog
        title: ""
        width: 520
        height: 340
        parent: Overlay.overlay
        x: (parent.width - width) / 2
        y: (parent.height - height) / 2
        standardButtons: Dialog.NoButton

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // red header strip
            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 56
                radius: Theme.radiusCard
                color: Theme.accent
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                Label {
                    anchors.centerIn: parent
                    text: "Add Download"
                    color: "#FFFFFF"
                    font.pixelSize: 16
                    font.bold: true
                }
            }

            // content (covers the strip's bottom corners with a flat surface)
            Rectangle {
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.topMargin: -Theme.radiusCard
                color: Theme.surface
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: 20
                    anchors.topMargin: Theme.radiusCard + 20
                    spacing: 14

                    ThemedLabel { text: "URL or magnet link"; font.bold: true }
                    ThemedField {
                        id: addUrlField
                        Layout.fillWidth: true
                        placeholderText: "https://…  or  magnet:?xt=urn:btih:…"
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        ThemedLabel {
                            text: "Destination:"
                            font.pixelSize: 12
                            color: Theme.textMuted
                        }
                        ThemedLabel {
                            text: window.fmtPath(window.chosenFolder || bridge.defaultDir())
                            Layout.fillWidth: true
                            elide: Text.ElideMiddle
                            font.pixelSize: 12
                            color: Theme.accent
                        }
                        SecondaryButton {
                            text: "Choose…"
                            onClicked: folderDialog.open()
                        }
                    }

                    Rectangle {
                        Layout.fillWidth: true
                        height: 1
                        color: Theme.border
                        Behavior on color { ColorAnimation { duration: Theme.animMs } }
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        ThemedLabel {
                            text: "…or pick a .torrent file"
                            font.pixelSize: 12
                            color: Theme.textMuted
                            Layout.fillWidth: true
                        }
                        SecondaryButton {
                            text: "Browse .torrent"
                            onClicked: torrentFileDialog.open()
                        }
                    }

                    Item { Layout.fillHeight: true }

                    RowLayout {
                        Layout.fillWidth: true
                        Item { Layout.fillWidth: true }
                        SecondaryButton {
                            text: "Cancel"
                            onClicked: addDialog.close()
                        }
                        PrimaryButton {
                            text: "Add"
                            onClicked: {
                                const url = addUrlField.text.trim()
                                if (!url) return
                                const dir = window.chosenFolder || bridge.defaultDir()
                                if (url.startsWith("magnet:"))
                                    bridge.prepareMagnet(url)
                                else
                                    bridge.addDownload(url, dir)
                                addUrlField.clear()
                                window.chosenFolder = ""
                                addDialog.close()
                            }
                        }
                    }
                }
            }
        }
    }

    // =======================================================================
    // SETTINGS DIALOG
    // =======================================================================
    ThemedDialog {
        id: settingsDialog
        title: ""
        width: 620
        height: 660
        parent: Overlay.overlay
        x: (parent.width - width) / 2
        y: (parent.height - height) / 2
        standardButtons: Dialog.NoButton

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // red header strip
            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 56
                radius: Theme.radiusCard
                color: Theme.accent
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                Label {
                    anchors.centerIn: parent
                    text: "Settings"
                    color: "#FFFFFF"
                    font.pixelSize: 16
                    font.bold: true
                }
            }

            // content
            Rectangle {
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.topMargin: -Theme.radiusCard
                color: Theme.surface
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                ScrollView {
                    anchors.fill: parent
                    anchors.margins: 20
                    anchors.topMargin: Theme.radiusCard + 20
                    clip: true
                    ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
                    ScrollBar.vertical.policy: ScrollBar.AsNeeded
                    contentWidth: availableWidth

                    // inner column — explicitly centered with a max width
                    ColumnLayout {
                        width: Math.min(parent.width - 48, 420)
                        x: (parent.width - width) / 2
                        spacing: 18

                        // ---- Appearance ----
                        ThemedLabel {
                            text: "Appearance"
                            Layout.alignment: Qt.AlignHCenter
                            font.bold: true
                            font.pixelSize: 14
                        }

                        ThemedLabel {
                            text: "Mode"
                            Layout.alignment: Qt.AlignHCenter
                            font.pixelSize: 12
                            color: Theme.textMuted
                        }
                        RowLayout {
                            Layout.alignment: Qt.AlignHCenter
                            spacing: 8
                            Repeater {
                                model: [
                                    { key: "dark",  label: "Dark"  },
                                    { key: "light", label: "Light" }
                                ]
                                delegate: Rectangle {
                                    radius: Theme.radiusSmall
                                    implicitWidth: 110
                                    implicitHeight: 34
                                    border.width: 1
                                    border.color: Theme.mode === modelData.key
                                                  ? Theme.accent
                                                  : Theme.border
                                    color: Theme.mode === modelData.key
                                           ? Theme.accent
                                           : (modeHover.hovered
                                                ? Theme.surfaceHover
                                                : Theme.surfaceActive)
                                    Behavior on color        { ColorAnimation { duration: Theme.animMs } }
                                    Behavior on border.color { ColorAnimation { duration: Theme.animMs } }

                                    HoverHandler { id: modeHover }
                                    MouseArea {
                                        anchors.fill: parent
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: Theme.setMode(modelData.key)
                                    }
                                    Label {
                                        anchors.centerIn: parent
                                        text: modelData.label
                                        font.pixelSize: 12
                                        font.bold: true
                                        color: Theme.mode === modelData.key
                                               ? "#FFFFFF"
                                               : Theme.text
                                    }
                                }
                            }
                        }

                        ThemedLabel {
                            text: "Accent colour"
                            Layout.alignment: Qt.AlignHCenter
                            font.pixelSize: 12
                            color: Theme.textMuted
                        }
                        RowLayout {
                            Layout.alignment: Qt.AlignHCenter
                            spacing: 12
                            Repeater {
                                model: [
                                    { key: "crimson", label: "Crimson", swatch: "#E63946" },
                                    { key: "cobalt",  label: "Cobalt",  swatch: "#2563EB" }
                                ]
                                delegate: RowLayout {
                                    spacing: 6
                                    Rectangle {
                                        width: 24; height: 24; radius: 6
                                        color: modelData.swatch
                                        border.width: 2
                                        border.color: Theme.accentName === modelData.key
                                                      ? Theme.text
                                                      : Theme.border
                                        Behavior on border.color { ColorAnimation { duration: Theme.animMs } }
                                        MouseArea {
                                            anchors.fill: parent
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: Theme.setAccent(modelData.key)
                                        }
                                    }
                                    ThemedLabel {
                                        text: modelData.label
                                        font.pixelSize: 12
                                        color: Theme.accentName === modelData.key
                                               ? Theme.text
                                               : Theme.textMuted
                                    }
                                }
                            }
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            height: 1
                            color: Theme.border
                            Behavior on color { ColorAnimation { duration: Theme.animMs } }
                        }

                        // ---- Connection ----
                        ThemedLabel {
                            text: "aria2 JSON-RPC"
                            Layout.alignment: Qt.AlignHCenter
                            font.bold: true
                            font.pixelSize: 14
                        }

                        ThemedLabel {
                            text: "Host"
                            Layout.alignment: Qt.AlignHCenter
                            font.pixelSize: 12
                            color: Theme.textMuted
                        }
                        ThemedField {
                            id: hostField
                            Layout.alignment: Qt.AlignHCenter
                            implicitWidth: 320
                            placeholderText: "localhost"
                        }

                        ThemedLabel {
                            text: "Port"
                            Layout.alignment: Qt.AlignHCenter
                            font.pixelSize: 12
                            color: Theme.textMuted
                        }
                        ThemedField {
                            id: portField
                            Layout.alignment: Qt.AlignHCenter
                            implicitWidth: 320
                            placeholderText: "1800"
                            inputMethodHints: Qt.ImhDigitsOnly
                            validator: IntValidator { bottom: 1; top: 65535 }
                            font.family: "DejaVu Sans Mono"
                        }

                        ThemedLabel {
                            text: "Secret"
                            Layout.alignment: Qt.AlignHCenter
                            font.pixelSize: 12
                            color: Theme.textMuted
                        }
                        ThemedField {
                            id: secretField
                            Layout.alignment: Qt.AlignHCenter
                            implicitWidth: 320
                            placeholderText: "(empty if aria2 has no --rpc-secret)"
                            echoMode: TextInput.PasswordEchoOnEdit
                        }

                        ThemedLabel {
                            Layout.alignment: Qt.AlignHCenter
                            text: "Endpoint: " + bridge.rpcUrl()
                            font.pixelSize: 11
                            color: Theme.textDim
                            font.family: "DejaVu Sans Mono"
                            wrapMode: Text.Wrap
                        }
                        ThemedLabel {
                            Layout.alignment: Qt.AlignHCenter
                            visible: window.connectionDetail.length > 0
                            text: (window.connected ? "✓ " : "✗ ") + window.connectionDetail
                            color: window.connected ? Theme.success : Theme.danger
                            font.pixelSize: 11
                            wrapMode: Text.Wrap
                        }

                        PrimaryButton {
                            Layout.alignment: Qt.AlignHCenter
                            text: "Apply RPC"
                            onClicked: {
                                window.connectionDetail = "Connecting…"
                                bridge.applyRpcConfig(hostField.text,
                                                      portField.text,
                                                      secretField.text)
                            }
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            height: 1
                            color: Theme.border
                            Behavior on color { ColorAnimation { duration: Theme.animMs } }
                        }

                        // ---- Downloads ----
                        ThemedLabel {
                            text: "Downloads"
                            Layout.alignment: Qt.AlignHCenter
                            font.bold: true
                            font.pixelSize: 14
                        }
                        ThemedLabel {
                            Layout.alignment: Qt.AlignHCenter
                            text: window.fmtPath(bridge.defaultDir())
                            elide: Text.ElideMiddle
                            font.pixelSize: 12
                            color: Theme.text
                        }
                        SecondaryButton {
                            Layout.alignment: Qt.AlignHCenter
                            text: "Change default folder"
                            onClicked: defaultFolderDialog.open()
                        }

                        ThemedLabel {
                            text: "Presets"
                            Layout.alignment: Qt.AlignHCenter
                            font.pixelSize: 12
                            color: Theme.textMuted
                        }
                        ColumnLayout {
                            Layout.alignment: Qt.AlignHCenter
                            spacing: 2
                            Repeater {
                                model: bridge.folderPresets()
                                ThemedLabel {
                                    Layout.alignment: Qt.AlignHCenter
                                    text: "• " + window.fmtPath(modelData)
                                    font.pixelSize: 11
                                    color: Theme.textDim
                                }
                            }
                        }

                        Item { Layout.fillHeight: true; implicitHeight: 8 }
                    }
                }
            }

            // footer
            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 56
                color: Theme.surface
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                RowLayout {
                    anchors.fill: parent
                    anchors.rightMargin: 20
                    Item { Layout.fillWidth: true }
                    SecondaryButton {
                        text: "Close"
                        onClicked: settingsDialog.close()
                    }
                }
            }
        }

        onOpened: {
            hostField.text   = bridge.rpcHost()
            portField.text   = bridge.rpcPort().toString()
            secretField.text = bridge.rpcSecret()
        }
    }

    // =======================================================================
    // FILE SELECTION DIALOG (torrents + magnets)
    // =======================================================================
    ListModel { id: filesModel }

    ThemedDialog {
        id: fileSelectDialog
        title: ""
        width: Math.min(window.width  * 0.9, 760)
        height: Math.min(window.height * 0.9, 640)
        parent: Overlay.overlay
        x: (parent.width - width) / 2
        y: (parent.height - height) / 2
        standardButtons: Dialog.NoButton
        closePolicy: Popup.CloseOnEscape

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // red header strip with the torrent name
            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 56
                radius: Theme.radiusCard
                color: Theme.accent
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                Label {
                    anchors.fill: parent
                    anchors.leftMargin: 24
                    anchors.rightMargin: 24
                    text: window.pendingTorrent
                          ? "Select files — " + window.pendingTorrent.name
                          : "Select files"
                    color: "#FFFFFF"
                    font.pixelSize: 16
                    font.bold: true
                    horizontalAlignment: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    elide: Text.ElideRight
                }
            }

            // content
            Rectangle {
                Layout.fillWidth: true
                Layout.fillHeight: true
                Layout.topMargin: -Theme.radiusCard
                color: Theme.surface
                Behavior on color { ColorAnimation { duration: Theme.animMs } }

                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: 20
                    anchors.topMargin: Theme.radiusCard + 20
                    spacing: 12

                    // destination row
                    RowLayout {
                        Layout.fillWidth: true
                        ThemedLabel {
                            text: "Destination:"
                            color: Theme.textMuted
                            font.pixelSize: 12
                        }
                        ThemedLabel {
                            text: window.fmtPath(window.chosenFolder || bridge.defaultDir())
                            Layout.fillWidth: true
                            elide: Text.ElideMiddle
                            font.pixelSize: 12
                            color: Theme.accent
                        }
                        SecondaryButton {
                            text: "Choose…"
                            onClicked: folderDialog.open()
                        }
                    }

                    // select-all / select-none
                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8
                        SecondaryButton {
                            text: "Select All"
                            onClicked: {
                                for (let i = 0; i < filesModel.count; i++)
                                    filesModel.setProperty(i, "checked", true)
                            }
                        }
                        SecondaryButton {
                            text: "Select None"
                            onClicked: {
                                for (let i = 0; i < filesModel.count; i++)
                                    filesModel.setProperty(i, "checked", false)
                            }
                        }
                        Item { Layout.fillWidth: true }
                    }

                    // file list
                    ListView {
                        Layout.fillWidth: true
                        Layout.fillHeight: true
                        clip: true
                        model: filesModel
                        spacing: 2

                        delegate: Rectangle {
                            width: ListView.view.width
                            height: 32
                            radius: Theme.radiusSmall
                            color: fileRow.hovered ? Theme.surfaceHover : "transparent"
                            Behavior on color { ColorAnimation { duration: Theme.animMs } }
                            HoverHandler { id: fileRow }

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 6
                                anchors.rightMargin: 6
                                spacing: 8
                                CheckBox {
                                    checked: model.checked
                                    onToggled: filesModel.setProperty(index, "checked", checked)
                                }
                                ThemedLabel {
                                    text: model.path
                                    elide: Text.ElideRight
                                    Layout.fillWidth: true
                                    font.pixelSize: 12
                                }
                                ThemedLabel {
                                    text: window.fmtBytes(model.length)
                                    font.pixelSize: 11
                                    font.family: "DejaVu Sans Mono"
                                    color: Theme.textDim
                                }
                            }
                        }
                    }

                    // actions
                    RowLayout {
                        Layout.fillWidth: true
                        Item { Layout.fillWidth: true }
                        SecondaryButton {
                            text: "Cancel"
                            onClicked: fileSelectDialog.close()
                        }
                        PrimaryButton {
                            text: "Download"
                            onClicked: {
                                const indices = []
                                for (let i = 0; i < filesModel.count; i++) {
                                    if (filesModel.get(i).checked)
                                        indices.push(filesModel.get(i).idx)
                                }
                                if (indices.length === 0) return
                                const dir = window.chosenFolder || bridge.defaultDir()
                                bridge.confirmTorrentAdd(
                                    window.pendingTorrent.torrent_path,
                                    indices.join(","),
                                    dir)
                                fileSelectDialog.close()
                            }
                        }
                    }
                }
            }
        }
    }

    // =======================================================================
    // NATIVE FILE / FOLDER PICKERS
    // =======================================================================
    FolderDialog {
        id: folderDialog
        title: "Choose download folder"
        onAccepted: window.chosenFolder = folderDialog.selectedFolder.toString()
    }
    FolderDialog {
        id: defaultFolderDialog
        title: "Choose default folder"
        onAccepted: bridge.setDefaultDir(defaultFolderDialog.selectedFolder.toString())
    }
    FileDialog {
        id: torrentFileDialog
        title: "Select .torrent file"
        nameFilters: ["Torrent files (*.torrent)", "All files (*)"]
        onAccepted: {
            addDialog.close()
            bridge.prepareTorrentFile(torrentFileDialog.selectedFile.toString())
        }
    }

    // =======================================================================
    // RIGHT-CLICK CONTEXT MENU + CONFIRM DELETE
    // =======================================================================
    Menu {
        id: rowActionsMenu

        // Per-row context captured when the menu was last opened
        property string menuGid:    ""
        property string menuStatus: ""
        property string menuDir:    ""

        // Pause / Resume — label + enabled depend on status
        MenuItem {
            text: rowActionsMenu.menuStatus === "active" ? "Pause" : "Resume"
            enabled: rowActionsMenu.menuGid !== ""
                     && rowActionsMenu.menuStatus !== "complete"
                     && rowActionsMenu.menuStatus !== "error"
                     && rowActionsMenu.menuStatus !== "removed"
            onTriggered: {
                if (rowActionsMenu.menuStatus === "active")
                    bridge.pause(rowActionsMenu.menuGid)
                else
                    bridge.resume(rowActionsMenu.menuGid)
            }
        }

        // Retry — only for finished/failed states
        MenuItem {
            text: "Retry"
            enabled: rowActionsMenu.menuGid !== ""
                     && (rowActionsMenu.menuStatus === "complete"
                         || rowActionsMenu.menuStatus === "error"
                         || rowActionsMenu.menuStatus === "removed")
            onTriggered: bridge.retry(rowActionsMenu.menuGid)
        }

        MenuSeparator {}

        // Open Folder
        MenuItem {
            text: "Open Folder"
            enabled: rowActionsMenu.menuDir !== ""
            onTriggered: bridge.openFolder(rowActionsMenu.menuDir)
        }

        MenuSeparator {}

        // Remove (aria2 list only)
        MenuItem {
            text: "Remove"
            enabled: rowActionsMenu.menuGid !== ""
            onTriggered: bridge.remove(rowActionsMenu.menuGid)
        }

        // Remove & Delete Files (confirmation dialog)
        MenuItem {
            text: "Remove And Delete Files"
            enabled: rowActionsMenu.menuGid !== ""
            onTriggered: confirmDeleteDialog.open()
        }
    }

    Dialog {
        id: confirmDeleteDialog
        modal: true
        title: ""
        width: 420
        parent: Overlay.overlay
        x: (parent.width - width) / 2
        y: (parent.height - height) / 2
        standardButtons: Dialog.Yes | Dialog.Cancel

        background: Rectangle {
            color: Theme.surface
            radius: Theme.radiusCard
            border.width: 1
            border.color: Theme.border
        }

        Label {
            anchors.fill: parent
            anchors.margins: 20
            wrapMode: Text.Wrap
            font.pixelSize: 13
            color: Theme.text
            text: "Remove this download from aria2 AND delete its files "
                + "from disk?\n\nThis cannot be undone."
        }

        onAccepted: {
            if (rowActionsMenu.menuGid !== "")
                bridge.removeWithFiles(rowActionsMenu.menuGid)
        }
    }

    // =======================================================================
    // SIGNAL HANDLERS — connections to the Python bridge
    // =======================================================================
    Connections {
        target: bridge

        // Torrent metadata ready → populate filesModel and open the dialog
        function onTorrentFilesReady(payload) {
            window.pendingTorrent = payload
            window.chosenFolder   = ""
            filesModel.clear()
            for (let i = 0; i < payload.files.length; i++) {
                const f = payload.files[i]
                filesModel.append({
                    idx:     f.index,
                    path:    f.path,
                    length:  f.length,
                    checked: true
                })
            }
            fileSelectDialog.open()
        }

        // Transient error → show floating banner
        function onErrorOccurred(msg) {
            errorLabel.text = msg
            errorLabel.visible = true
            errorTimer.start()
        }

        // Connection state → green/red pill + optional banner
        function onConnectionChanged(ok, detail) {
            window.connected = ok
            window.connectionDetail = detail
        }

        // Global speed → header readout
        function onGlobalStatChanged(stat) {
            globalSpeed.text =
                "↓ " + window.fmtSpeed(parseInt(stat.downloadSpeed || 0))
              + "   ↑ " + window.fmtSpeed(parseInt(stat.uploadSpeed || 0))
        }

        // Per-bucket counts → label under the error banner
        function onCountsChanged(active, waiting, stopped) {
            countsLabel.text = active + " active · "
                             + waiting + " waiting · "
                             + stopped + " stopped"
        }
    }

    // =======================================================================
    // FLOATING ERROR TOAST (auto-hides after 5 s)
    // =======================================================================
    Label {
        id: errorLabel
        visible: false
        width: Math.min(window.width - 40, 600)
        x: (window.width - width) / 2
        y: window.height - height - 24
        wrapMode: Text.Wrap
        font.pixelSize: 12
        color: "#FFFFFF"
        padding: 10
        background: Rectangle {
            color: Theme.danger
            radius: Theme.radiusSmall
            Behavior on color { ColorAnimation { duration: Theme.animMs } }
        }
    }

    Timer {
        id: errorTimer
        interval: 5000
        onTriggered: errorLabel.visible = false
    }
}
