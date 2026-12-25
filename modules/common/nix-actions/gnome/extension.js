import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Shell from 'gi://Shell';
import St from 'gi://St';

import {Extension, gettext as _} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as Util from 'resource:///org/gnome/shell/misc/util.js';

const COMMAND = 'nix-actions';
const DESKTOP_FILE = 'org.noid.NixActions.desktop';

export default class NixActionsButton extends Extension {
    enable() {
        if (this._addButton())
            return;

        // The shell fills Quick Settings in asynchronously, so at login the power button
        // usually does not exist yet when extensions are enabled.
        let tries = 60;
        this._waiting = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 500, () => {
            if (this._addButton()) {
                this._waiting = null;
                return GLib.SOURCE_REMOVE;
            }
            if (--tries > 0)
                return GLib.SOURCE_CONTINUE;
            this._waiting = null;
            console.warn('[nix-actions] could not find the power button row; ' +
                'the GNOME Shell layout may have changed.');
            return GLib.SOURCE_REMOVE;
        });
    }

    _addButton() {
        // The row of buttons at the bottom of the system menu
        // (screenshot, settings, lock, power). The power button is its last child.
        const system = Main.panel.statusArea.quickSettings?._system;
        const row = (system?._systemItem ?? system?.quickSettingsItems?.[0])?.child;
        const powerButton = row?.get_last_child();

        if (!row || !powerButton)
            return false;

        this._button = new St.Button({
            style_class: 'icon-button',
            can_focus: true,
            accessible_name: _('Nix Actions'),
            child: new St.Icon({
                gicon: new Gio.ThemedIcon({
                    names: [
                        'system-software-update-symbolic',
                        'software-update-available-symbolic',
                        'view-refresh-symbolic',
                    ],
                }),
            }),
        });

        this._button.connect('clicked', () => {
            Main.panel.closeQuickSettings();
            // Spawned again, the command has no startup token, so a window that is already
            // open would only announce that it "is ready" instead of coming to the front.
            const app = Shell.AppSystem.get_default().lookup_app(DESKTOP_FILE);
            if (app)
                app.activate();
            else
                Util.spawn([COMMAND]);
        });

        row.insert_child_below(this._button, powerButton);
        return true;
    }

    disable() {
        if (this._waiting) {
            GLib.source_remove(this._waiting);
            this._waiting = null;
        }
        this._button?.destroy();
        this._button = null;
    }
}
