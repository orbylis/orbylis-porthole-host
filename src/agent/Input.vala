/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* The viewer's input messages: binary, little-endian, positions in 65535ths of the picture, keys named as a browser
 * names them (KeyboardEvent.code). */
namespace PortholeHost {
    public class Input : Object {
        private const int BTN_LEFT = 0x110;
        private const int[] BUTTONS = { 0x110, 0x112, 0x111, 0x113, 0x114 };
        /* What one notch is from the viewer, and in Mutter */
        private const double NOTCH_IN = 50.0;
        private const double NOTCH_OUT = 10.0;

        private Desktop desktop;
        private int width;
        private int height;
        private GenericSet<uint> keys = new GenericSet<uint> (direct_hash, direct_equal);
        private uint buttons = 0;
        private static HashTable<string, uint>? codes = null;

        public Input (Desktop desktop, int width, int height) {
            this.desktop = desktop;
            this.width = width;
            this.height = height;
        }

        public void handle (uint8[] data) {
            if (data.length < 1) {
                return;
            }
            switch (data[0]) {
                case 0x01: /* move */
                    if (data.length >= 10) {
                        move (u16 (data, 2), u16 (data, 4));
                    }
                    break;
                case 0x02: /* button down, up */
                case 0x03:
                    if (data.length >= 11 && data[2] < BUTTONS.length) {
                        move (u16 (data, 3), u16 (data, 5));
                        var down = data[0] == 0x02;
                        var bit = 1u << data[2];
                        if (down != ((buttons & bit) != 0)) {
                            buttons ^= bit;
                            desktop.button (BUTTONS[data[2]], down);
                        }
                    }
                    break;
                case 0x04: /* wheel */
                    if (data.length >= 15) {
                        if ((data[2] & 0x02) != 0) {
                            move (u16 (data, 3), u16 (data, 5));
                        }
                        var dx = f32 (data, 7);
                        var dy = f32 (data, 11);
                        if (dx.is_finite () && dy.is_finite ()) {
                            desktop.scroll (dx.clamp (-10000, 10000) * NOTCH_OUT / NOTCH_IN,
                                            dy.clamp (-10000, 10000) * NOTCH_OUT / NOTCH_IN);
                        }
                    }
                    break;
                case 0x05: /* key down, up */
                case 0x06:
                    if (data.length >= 4 && data.length >= 4 + data[3]) {
                        key (((string) data[4 : 4 + data[3]]).substring (0, data[3]), data[0] == 0x05);
                    }
                    break;
                case 0x07: /* text */
                    if (data.length >= 3) {
                        var length = u16 (data, 1);
                        if (length > 0 && data.length >= 3 + length) {
                            var copy = new uint8[length + 1];
                            Memory.copy (copy, &data[3], length);
                            unowned var text = (string) copy;
                            if (text.validate ()) {
                                desktop.type_text (text);
                            }
                        }
                    }
                    break;
            }
        }

        /* Nothing stays held when the viewer goes */
        public void release_all () {
            keys.foreach ((code) => desktop.key (code, false));
            keys.remove_all ();
            for (var i = 0; i < BUTTONS.length; i++) {
                if ((buttons & (1u << i)) != 0) {
                    desktop.button (BUTTONS[i], false);
                }
            }
            buttons = 0;
        }

        private void move (uint x, uint y) {
            desktop.pointer (x / 65535.0 * (width - 1), y / 65535.0 * (height - 1));
        }

        private void key (string code, bool down) {
            var evdev = evdev_code (code);
            if (evdev == 0) {
                return;
            }
            if (down) {
                keys.add (evdev);
            } else {
                keys.remove (evdev);
            }
            desktop.key (evdev, down);
        }

        /* 0 if there is no such key */
        public static uint evdev_code (string code) {
            if (codes == null) {
                codes = new HashTable<string, uint> (str_hash, str_equal);
                /* In the order of the evdev codes, from 1 (Escape) */
                string[] rows = ("Escape Digit1 Digit2 Digit3 Digit4 Digit5 Digit6 Digit7 Digit8 Digit9 Digit0 Minus "
                    + "Equal Backspace Tab KeyQ KeyW KeyE KeyR KeyT KeyY KeyU KeyI KeyO KeyP BracketLeft BracketRight "
                    + "Enter ControlLeft KeyA KeyS KeyD KeyF KeyG KeyH KeyJ KeyK KeyL Semicolon Quote Backquote "
                    + "ShiftLeft Backslash KeyZ KeyX KeyC KeyV KeyB KeyN KeyM Comma Period Slash ShiftRight "
                    + "NumpadMultiply AltLeft Space CapsLock F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 NumLock ScrollLock Numpad7 "
                    + "Numpad8 Numpad9 NumpadSubtract Numpad4 Numpad5 Numpad6 NumpadAdd Numpad1 Numpad2 Numpad3 Numpad0 "
                    + "NumpadDecimal").split (" ");
                for (var i = 0; i < rows.length; i++) {
                    codes[rows[i]] = i + 1;
                }
                string[] names = { "IntlBackslash", "F11", "F12", "IntlRo", "Convert", "KanaMode", "NonConvert",
                                   "NumpadEnter", "ControlRight", "NumpadDivide", "PrintScreen", "AltRight", "Home",
                                   "ArrowUp", "PageUp", "ArrowLeft", "ArrowRight", "End", "ArrowDown", "PageDown",
                                   "Insert", "Delete", "AudioVolumeMute", "AudioVolumeDown", "AudioVolumeUp",
                                   "NumpadEqual", "Pause", "IntlYen", "MetaLeft", "MetaRight", "ContextMenu" };
                uint[] values = { 86, 87, 88, 89, 92, 93, 94, 96, 97, 98, 99, 100, 102, 103, 104, 105, 106, 107, 108,
                                  109, 110, 111, 113, 114, 115, 117, 119, 124, 125, 126, 127 };
                for (var i = 0; i < names.length; i++) {
                    codes[names[i]] = values[i];
                }
            }
            return codes[code];
        }

        private static uint u16 (uint8[] data, int at) {
            return data[at] | (data[at + 1] << 8);
        }

        private static float f32 (uint8[] data, int at) {
            uint32 bits = data[at] | (data[at + 1] << 8) | (data[at + 2] << 16) | ((uint32) data[at + 3] << 24);
            float value = 0;
            Memory.copy (&value, &bits, 4);
            return value;
        }
    }
}
