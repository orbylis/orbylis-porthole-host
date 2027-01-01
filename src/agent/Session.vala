/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* One viewer at this desktop, from its offer until it leaves */
namespace PortholeHost {
    [DBus (name = "org.orbylis.gala.RemoteAccess")]
    private interface Shell : Object {
        public signal void porthole_local_input ();
        public abstract async void set_porthole_client (bool connected, bool trusted) throws Error;
    }

    [DBus (name = "org.freedesktop.Notifications")]
    private interface Notifications : Object {
        public signal void action_invoked (uint32 id, string action);
        public abstract async uint32 notify (string app_name, uint32 replaces_id, string app_icon, string summary,
                                             string body, string[] actions, HashTable<string, Variant> hints,
                                             int32 timeout) throws Error;
        public abstract async void close_notification (uint32 id) throws Error;
    }

    public class Request : Object {
        public string offer;
        public int width = 1920;
        public int height = 1080;
        public int fps = 60;
        public double scale = 1.0;
        public bool audio = true;
        /* The viewer's screen shows HDR */
        public bool hdr = false;
        /* A paired computer: no password was asked, so none is asked at the lock screen either */
        public bool trusted = false;
    }

    public class Session : Object {
        public string id { get; private set; default = Uuid.string_random (); }

        private Desktop? desktop = null;
        private Media? media = null;
        private Input? input = null;
        private Shell? shell = null;
        private Notifications? notifications = null;
        private uint32 notification = 0;
        /* Held while someone is connected: the computer does not suspend under them */
        private UnixInputStream? awake = null;
        private bool trusted = false;
        public bool hdr { get; private set; default = false; }
        private bool closed = false;
        private bool test;

        public signal void ended ();

        /* `test`: no Gala to tell, and no sound server but PipeWire itself */
        public Session (bool test) {
            this.test = test;
        }

        public async string start (Request request) throws Error {
            trusted = request.trusted;
            /* Before the picture exists: a locked screen is all a password viewer may see first. A compositor that
             * cannot be told gets no viewer. */
            yield tell_shell (true);

            desktop = yield Desktop.open ();
            desktop.closed.connect (on_desktop_closed);
            desktop.clipboard_changed.connect (on_clipboard_changed);

            media = new Media ();
            input = new Input (desktop, request.width, request.height);
            media.input.connect (on_input);
            media.message.connect (on_word);
            media.ended.connect (on_media_ended);

            var answer = yield media.answer (request.offer, desktop.node, request.width, request.height, request.fps,
                                             request.audio, true, request.hdr);
            hdr = media.hdr;
            message ("%s %dx%d@%d%s with %s", media.codec, request.width, request.height, request.fps,
                     hdr ? " HDR" : "", media.encoder);
            if (request.scale > 1 || hdr) {
                set_up_screen.begin (request.scale, request.width, request.height);
            }
            notify_person.begin ();
            stay_awake.begin ();
            return answer;
        }

        /* Methods, so that what this owns does not hold it in return (see Media) */
        private void on_desktop_closed () {
            stop.begin ("The session was stopped on that computer");
        }

        private void on_clipboard_changed () {
            /* "There is something new: fetch it" */
            media.send ({ 0x12, 0x01, 0, 0, 0, 0 });
        }

        private void on_input (Bytes data) {
            input.handle (data.get_data ());
        }

        private void on_word (string text) {
            if (text == "request-keyframe" || text == "video-ready") {
                media.send_keyframe ();
            }
        }

        private void on_media_ended (string why) {
            stop.begin (why);
        }

        /* Someone is at this computer: their screens are theirs again */
        private void on_local_input () {
            stop.begin ("Someone used that computer");
        }

        private void on_action (uint32 id, string action) {
            if (id == notification && action == "disconnect") {
                stop.begin ("Disconnected from the notification");
            }
        }

        private async void tell_shell (bool connected) throws Error {
            try {
                if (shell == null) {
                    shell = yield Bus.get_proxy<Shell> (BusType.SESSION, "org.orbylis.gala",
                                                        "/org/orbylis/gala/RemoteAccess");
                    shell.porthole_local_input.connect (on_local_input);
                }
                yield shell.set_porthole_client (connected, trusted);
            } catch (Error e) {
                if (!test) {
                    throw e;
                }
                debug ("%s", e.message);
            }
        }

        public async string read_clipboard () throws Error {
            return desktop == null ? "" : yield desktop.read_clipboard ();
        }

        public async void offer_clipboard (string text) throws Error {
            if (desktop != null) {
                yield desktop.offer_clipboard (text);
            }
        }

        public async void stop (string why) {
            if (closed) {
                return;
            }
            closed = true;
            awake = null;
            message ("Session ended: %s", why);
            if (media != null) {
                var word = why == "replaced" ? "session-replaced" :
                           why == "Someone used that computer" ? "session-taken-back" : null;
                if (word != null) {
                    media.send_word (word);
                    /* Sent on a thread of its own: stopped at once, the pipeline would take the word with it */
                    Timeout.add (300, stop.callback);
                    yield;
                }
                input.release_all ();
                media.stop ();
            }
            if (desktop != null) {
                yield desktop.close ();
            }
            try {
                yield tell_shell (false);
            } catch (Error e) {
                warning ("%s", e.message);
            }
            if (notifications != null && notification != 0) {
                try {
                    yield notifications.close_notification (notification);
                } catch (Error e) {
                    debug ("%s", e.message);
                }
            }
            ended ();
        }

        private async void stay_awake () {
            try {
                var bus = yield Bus.get (BusType.SYSTEM);
                UnixFDList fds;
                var reply = yield bus.call_with_unix_fd_list (
                    "org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "Inhibit",
                    new Variant ("(ssss)", "sleep:idle", "Remote Control", "Another computer is connected", "block"),
                    new VariantType ("(h)"), DBusCallFlags.NONE, -1, null, null, out fds);
                var fd = fds.get (reply.get_child_value (0).get_handle ());
                if (closed) {
                    Posix.close (fd);
                } else {
                    awake = new UnixInputStream (fd, true);
                }
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        /* Gala shows an indicator with Stop for any remote session; this says it once, out loud */
        private async void notify_person () {
            try {
                notifications = yield Bus.get_proxy<Notifications> (BusType.SESSION, "org.freedesktop.Notifications",
                                                                    "/org/freedesktop/Notifications");
                notifications.action_invoked.connect (on_action);
                var hints = new HashTable<string, Variant> (str_hash, str_equal);
                hints["desktop-entry"] = new Variant.string ("org.orbylis.Porthole");
                notification = yield notifications.notify (
                    "Remote Control", 0, "preferences-desktop-remote-desktop",
                    dgettext ("orbylis-porthole-host", "This computer is being controlled"),
                    dgettext ("orbylis-porthole-host", "Another computer can see and use this desktop."),
                    { "disconnect", dgettext ("orbylis-porthole-host", "Disconnect") }, hints, 10000);
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        /* The new monitor starts at scale 1 and SDR; give it the viewer's scale, if Mutter offers it for this size, and
         * HDR if that is what is being sent */
        private async void set_up_screen (double wanted, int width, int height) {
            /* The monitor appears once the picture is being taken */
            Timeout.add (1500, set_up_screen.callback);
            yield;
            if (closed) {
                return;
            }
            try {
                var bus = yield Bus.get (BusType.SESSION);
                var state = yield bus.call (
                    "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                    "org.gnome.Mutter.DisplayConfig", "GetCurrentState", null, null, DBusCallFlags.NONE, -1);
                foreach (var monitor in state.get_child_value (1)) {
                    var connector = monitor.get_child_value (0).get_child_value (0).get_string ();
                    if (!connector.has_prefix ("Meta-")) {
                        continue;
                    }
                    foreach (var mode in monitor.get_child_value (1)) {
                        if (mode.get_child_value (1).get_int32 () != width
                            || mode.get_child_value (2).get_int32 () != height) {
                            continue;
                        }
                        double best = 1.0;
                        foreach (var scale in mode.get_child_value (5)) {
                            if (Math.fabs (scale.get_double () - wanted) < Math.fabs (best - wanted)) {
                                best = scale.get_double ();
                            }
                        }
                        var monitors = new VariantBuilder (new VariantType ("a(ssa{sv})"));
                        Variant[] settings = {};
                        if (hdr) {
                            settings += new Variant.dict_entry (new Variant.string ("color-mode"),
                                                                new Variant.variant (new Variant.uint32 (1))); /* BT.2100 */
                        }
                        monitors.add ("(ss@a{sv})", connector, mode.get_child_value (0).get_string (),
                                      new Variant.array (new VariantType ("{sv}"), settings));
                        var logical = new VariantBuilder (new VariantType ("a(iiduba(ssa{sv}))"));
                        logical.add ("(iidub@a(ssa{sv}))", 0, 0, best, 0u, true, monitors.end ());
                        yield bus.call (
                            "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                            "org.gnome.Mutter.DisplayConfig", "ApplyMonitorsConfig", new Variant (
                                "(uu@a(iiduba(ssa{sv}))@a{sv})", state.get_child_value (0).get_uint32 (), 1u,
                                logical.end (), new Variant.array (new VariantType ("{sv}"), {})),
                            null, DBusCallFlags.NONE, -1);
                        return;
                    }
                }
            } catch (Error e) {
                warning ("Could not set up the screen: %s", e.message);
            }
        }
    }
}
