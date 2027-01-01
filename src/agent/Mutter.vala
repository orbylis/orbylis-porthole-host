/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* What Mutter gives a remote session: a virtual monitor as a PipeWire stream, input, and the clipboard. The monitor's
 * size and rate are whatever the stream's consumer asks for. */
namespace PortholeHost {
    [DBus (name = "org.gnome.Mutter.RemoteDesktop")]
    private interface MutterRemoteDesktop : Object {
        public abstract async ObjectPath create_session () throws Error;
    }

    [DBus (name = "org.gnome.Mutter.RemoteDesktop.Session")]
    private interface MutterRemoteSession : Object {
        public abstract string session_id { owned get; }
        public signal void closed ();
        public signal void selection_owner_changed (HashTable<string, Variant> options);
        public signal void selection_transfer (string mime_type, uint32 serial);
        public abstract async void start () throws Error;
        public abstract async void stop () throws Error;
        public abstract void notify_keyboard_keycode (uint32 keycode, bool state) throws Error;
        public abstract void notify_keyboard_keysym (uint32 keysym, bool state) throws Error;
        public abstract void notify_pointer_button (int32 button, bool state) throws Error;
        public abstract void notify_pointer_axis (double dx, double dy, uint32 flags) throws Error;
        public abstract void notify_pointer_motion_absolute (string stream, double x, double y) throws Error;
        public abstract async void enable_clipboard (HashTable<string, Variant> options) throws Error;
        public abstract async void set_selection (HashTable<string, Variant> options) throws Error;
        public abstract async UnixInputStream selection_read (string mime_type) throws Error;
        public abstract async UnixOutputStream selection_write (uint32 serial) throws Error;
        public abstract async void selection_write_done (uint32 serial, bool success) throws Error;
    }

    [DBus (name = "org.gnome.Mutter.ScreenCast")]
    private interface MutterScreenCast : Object {
        public abstract async ObjectPath create_session (HashTable<string, Variant> properties) throws Error;
    }

    [DBus (name = "org.gnome.Mutter.ScreenCast.Session")]
    private interface MutterCastSession : Object {
        public abstract async ObjectPath record_virtual (HashTable<string, Variant> properties) throws Error;
    }

    [DBus (name = "org.gnome.Mutter.ScreenCast.Stream", name = "org.gnome.Mutter.ScreenCast.Stream")]
    private interface MutterCastStream : Object {
        [DBus (name = "PipeWireStreamAdded")]
        public signal void pipewire_stream_added (uint32 node_id);
    }

    public class Desktop : Object {
        private const string[] TEXT_TYPES = { "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING" };

        private MutterRemoteSession session;
        private MutterCastStream stream;
        private string stream_path;
        private bool clipboard_ready = false;
        private string[] offered_types = {};
        private string? set_text = null;

        public uint node { get; private set; }

        /* Mutter ended the session: the person pressed Stop, or the compositor is going away */
        public signal void closed ();
        /* Something was copied over there */
        public signal void clipboard_changed ();

        public static async Desktop open () throws Error {
            var desktop = new Desktop ();
            yield desktop.start ();
            return desktop;
        }

        private async void start () throws Error {
            var remote = yield Bus.get_proxy<MutterRemoteDesktop> (BusType.SESSION, "org.gnome.Mutter.RemoteDesktop",
                                                                   "/org/gnome/Mutter/RemoteDesktop");
            var session_path = yield remote.create_session ();
            session = yield Bus.get_proxy<MutterRemoteSession> (BusType.SESSION, "org.gnome.Mutter.RemoteDesktop",
                                                                session_path);
            session.closed.connect (on_closed);

            var cast = yield Bus.get_proxy<MutterScreenCast> (BusType.SESSION, "org.gnome.Mutter.ScreenCast",
                                                              "/org/gnome/Mutter/ScreenCast");
            var properties = new HashTable<string, Variant> (str_hash, str_equal);
            properties["remote-desktop-session-id"] = new Variant.string (session.session_id);
            var cast_path = yield cast.create_session (properties);
            var cast_session = yield Bus.get_proxy<MutterCastSession> (BusType.SESSION, "org.gnome.Mutter.ScreenCast",
                                                                       cast_path);

            var record = new HashTable<string, Variant> (str_hash, str_equal);
            record["cursor-mode"] = new Variant.uint32 (1); /* in the picture */
            record["is-platform"] = new Variant.boolean (true); /* a monitor, not something to show the person */
            stream_path = yield cast_session.record_virtual (record);
            stream = yield Bus.get_proxy<MutterCastStream> (BusType.SESSION, "org.gnome.Mutter.ScreenCast", stream_path);

            ulong added = stream.pipewire_stream_added.connect ((id) => {
                node = id;
                start.callback ();
            });
            uint timeout = 0;
            timeout = Timeout.add_seconds (10, () => {
                timeout = 0;
                start.callback ();
                return Source.REMOVE;
            });
            session.start.begin ((object, result) => {
                try {
                    session.start.end (result);
                } catch (Error e) {
                    warning ("Could not start the session: %s", e.message);
                }
            });
            yield;
            stream.disconnect (added);
            if (timeout != 0) {
                Source.remove (timeout);
            }
            if (node == 0) {
                throw new IOError.TIMED_OUT ("The compositor gave no picture");
            }
            yield start_clipboard ();
        }

        public async void close () {
            try {
                yield session.stop ();
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        /* Input */

        public void key (uint32 evdev, bool pressed) {
            try {
                session.notify_keyboard_keycode (evdev, pressed);
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        public void type_text (string text) {
            unichar character;
            for (int i = 0; text.get_next_char (ref i, out character);) {
                uint32 keysym = character == '\n' ? 0xff0d : character == '\t' ? 0xff09
                                : character < 0x100 ? (uint32) character : 0x01000000 | (uint32) character;
                try {
                    session.notify_keyboard_keysym (keysym, true);
                    session.notify_keyboard_keysym (keysym, false);
                } catch (Error e) {
                    debug ("%s", e.message);
                }
            }
        }

        public void pointer (double x, double y) {
            try {
                session.notify_pointer_motion_absolute (stream_path, x, y);
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        public void button (int evdev, bool pressed) {
            try {
                session.notify_pointer_button (evdev, pressed);
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        public void scroll (double dx, double dy) {
            try {
                session.notify_pointer_axis (dx, dy, 0);
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        /* Clipboard: text only */

        /* Methods: the proxy is ours, and a closure on it would hold us */
        private void on_closed () {
            closed ();
        }

        private void on_selection_owner_changed (HashTable<string, Variant> options) {
            var mine = options.lookup ("session-is-owner");
            if (mine != null && mine.get_boolean ()) {
                return;
            }
            offered_types = {};
            var types = options.lookup ("mime-types");
            if (types != null) {
                /* Mutter wraps the list in a tuple here, and takes a plain one in SetSelection */
                offered_types = (types.is_of_type (VariantType.STRING_ARRAY) ? types : types.get_child_value (0))
                                    .dup_strv ();
            }
            set_text = null;
            if (text_type () != null) {
                clipboard_changed ();
            }
        }

        private void on_selection_transfer (string mime_type, uint32 serial) {
            write_clipboard.begin (serial);
        }

        private async void start_clipboard () {
            session.selection_owner_changed.connect (on_selection_owner_changed);
            session.selection_transfer.connect (on_selection_transfer);
            try {
                yield session.enable_clipboard (new HashTable<string, Variant> (str_hash, str_equal));
                clipboard_ready = true;
            } catch (Error e) {
                warning ("No clipboard: %s", e.message);
            }
        }

        private unowned string? text_type () {
            foreach (unowned var wanted in TEXT_TYPES) {
                if (wanted in offered_types) {
                    return wanted;
                }
            }
            return null;
        }

        public async string read_clipboard () throws Error {
            if (set_text != null) {
                return set_text;
            }
            unowned var type = text_type ();
            if (!clipboard_ready || type == null) {
                return "";
            }
            var input = yield session.selection_read (type);
            var bytes = new ByteArray ();
            /* A clipboard is not a file transfer */
            while (bytes.len < 4 * 1024 * 1024) {
                var part = yield input.read_bytes_async (65536);
                if (part.get_size () == 0) {
                    break;
                }
                bytes.append (part.get_data ());
            }
            yield input.close_async ();
            bytes.append ({ 0 });
            unowned var text = (string) bytes.data;
            return text.validate () ? text : "";
        }

        public async void offer_clipboard (string text) throws Error {
            if (!clipboard_ready) {
                return;
            }
            set_text = text;
            var options = new HashTable<string, Variant> (str_hash, str_equal);
            options["mime-types"] = new Variant.strv (TEXT_TYPES);
            yield session.set_selection (options);
        }

        private async void write_clipboard (uint32 serial) {
            var success = false;
            try {
                var output = yield session.selection_write (serial);
                if (set_text != null) {
                    yield output.write_all_async (set_text.data, Priority.DEFAULT, null, null);
                    success = true;
                }
                yield output.close_async ();
            } catch (Error e) {
                debug ("Clipboard not given: %s", e.message);
            }
            try {
                yield session.selection_write_done (serial, success);
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }
    }
}
