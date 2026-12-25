import QtQuick
import QtQuick.Layouts

import org.kde.plasma.plasmoid
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasma5support as P5Support
import org.kde.kirigami as Kirigami
import org.kde.taskmanager as TaskManager

PlasmoidItem {
    id: root

    readonly property string command: "nix-actions"
    readonly property string windowId: "org.noid.NixActions"

    preferredRepresentation: fullRepresentation
    toolTipSubText: i18n("Rebuild, update, add programs, clean up")

    Plasmoid.icon: "system-software-update"
    Plasmoid.title: i18n("Nix Actions")
    Plasmoid.backgroundHints: PlasmaCore.Types.NoBackground

    // The " # <time>" suffix makes every click a new source for the executable engine;
    // otherwise clicks are ignored while an earlier command (e.g. a rebuild) still runs.
    Plasmoid.onActivated: {
        if (!raiseWindow()) {
            executable.connectSource(root.command + " # " + Date.now());
        }
    }

    // Starting the command again cannot raise a window that is already open: the executable
    // engine passes no activation token, so KWin only marks the window as wanting attention.
    // Plasma's own task manager is allowed to raise it.
    function raiseWindow() {
        for (let row = 0; row < tasks.count; row++) {
            const index = tasks.makeModelIndex(row);
            // The id ends in ".desktop" when Plasma found the window's desktop file.
            const id = String(tasks.data(index, TaskManager.AbstractTasksModel.AppId)).replace(/\.desktop$/, "");
            if (id === root.windowId && tasks.data(index, TaskManager.AbstractTasksModel.IsWindow)) {
                tasks.requestActivate(index);
                return true;
            }
        }
        return false;
    }

    TaskManager.TasksModel {
        id: tasks
        groupMode: TaskManager.TasksModel.GroupDisabled
    }

    Layout.minimumWidth: Kirigami.Units.iconSizes.medium
    Layout.minimumHeight: Kirigami.Units.iconSizes.medium
    Layout.maximumWidth: Layout.minimumWidth
    Layout.maximumHeight: Layout.minimumHeight
    Layout.preferredWidth: Layout.minimumWidth
    Layout.preferredHeight: Layout.minimumHeight

    P5Support.DataSource {
        id: executable
        engine: "executable"
        connectedSources: []
        onNewData: (sourceName, data) => disconnectSource(sourceName)
    }

    MouseArea {
        id: mouseArea
        anchors.fill: parent

        activeFocusOnTab: true
        hoverEnabled: true

        onClicked: Plasmoid.activated()

        Keys.onPressed: event => {
            switch (event.key) {
            case Qt.Key_Space:
            case Qt.Key_Enter:
            case Qt.Key_Return:
            case Qt.Key_Select:
                Plasmoid.activated();
                break;
            }
        }

        Accessible.name: Plasmoid.title
        Accessible.description: root.toolTipSubText
        Accessible.role: Accessible.Button
        Accessible.onPressAction: Plasmoid.activated()

        Kirigami.Icon {
            anchors.fill: parent
            active: mouseArea.containsMouse
            source: Plasmoid.icon
            fallback: "view-refresh"
        }

        PlasmaCore.ToolTipArea {
            anchors.fill: parent
            mainText: Plasmoid.title
            subText: root.toolTipSubText
            textFormat: Text.PlainText
        }
    }
}
