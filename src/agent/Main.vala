/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/**
 * orbylis-porthole-agent: the signed-in person's side of Remote Control. It speaks TailRemote's HTTP on a socket in
 * their runtime folder and nowhere else. Who may reach it:
 *   - orbylis-porthole-hostd (root), for a person it has just checked the password of;
 *   - orbylis-pairing-bridge running as this person, for a computer they have paired: trusted.
 */
namespace PortholeHost {
    public class Api : Object {
        /* There while Remote Control is turned on for this computer (hostd makes it) */
        private const string SWITCH = "/run/orbylis-porthole/on";

        private Session? session = null;
        private FileMonitor? monitor = null;
        public bool test = false;
        /* Only in the test build */
        public bool test_trusted = false;

        public Api (Soup.Server server, bool test) {
            this.test = test;
            server.add_handler ("/api", (server, message, path, query) => {
                message.pause ();
                handle.begin (message, path, () => message.unpause ());
            });
            if (!test) {
                try {
                    monitor = File.new_for_path (SWITCH).monitor_file (FileMonitorFlags.NONE);
                    monitor.changed.connect (() => {
                        if (session != null && !FileUtils.test (SWITCH, FileTest.EXISTS)) {
                            session.stop.begin ("Remote Control was turned off");
                        }
                    });
                } catch (Error e) {
                    warning ("%s", e.message);
                }
            }
        }

        private delegate void Done ();

        private static void reply (Soup.ServerMessage message, uint status, Json.Builder builder) {
            var generator = new Json.Generator () { root = builder.get_root () };
            message.set_status (status, null);
            message.set_response ("application/json", Soup.MemoryUse.COPY, generator.to_data (null).data);
        }

        private static void fail (Soup.ServerMessage message, uint status, string error) {
            var builder = new Json.Builder ();
            builder.begin_object ().set_member_name ("error").add_string_value (error).end_object ();
            reply (message, status, builder);
        }

        private static void ok (Soup.ServerMessage message) {
            var builder = new Json.Builder ();
            builder.begin_object ().set_member_name ("ok").add_boolean_value (true).end_object ();
            reply (message, 200, builder);
        }

        /* Whether the caller may be here, and whether as a paired computer */
        private bool admit (Soup.ServerMessage message, out bool trusted) {
            trusted = test_trusted;
            if (test) {
                return true;
            }
            try {
                var credentials = message.get_socket ().get_credentials ();
                var uid = credentials.get_unix_user ();
                if (uid == 0) {
                    return true;
                }
                if (uid != Posix.getuid ()) {
                    return false;
                }
                var program = FileUtils.read_link ("/proc/%d/exe".printf ((int) credentials.get_unix_pid ()));
                trusted = program == "/usr/bin/orbylis-pairing-bridge";
                return trusted;
            } catch (Error e) {
                debug ("%s", e.message);
                return false;
            }
        }

        private Json.Object? body_of (Soup.ServerMessage message) {
            var bytes = message.get_request_body ().flatten ();
            if (bytes.get_size () == 0 || bytes.get_size () > 8 * 1024 * 1024) {
                return null;
            }
            try {
                var parser = new Json.Parser ();
                parser.load_from_data ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
                var root = parser.get_root ();
                return root != null && root.get_node_type () == Json.NodeType.OBJECT ? root.get_object () : null;
            } catch (Error e) {
                return null;
            }
        }

        private async void handle (Soup.ServerMessage message, string path, owned Done done) {
            bool trusted;
            unowned var method = message.get_method ();
            if (!test && !FileUtils.test (SWITCH, FileTest.EXISTS)) {
                fail (message, 403, "Remote Control is turned off on that computer.");
            } else if (!admit (message, out trusted)) {
                fail (message, 403, "Not allowed.");
            } else if (method == "GET" && path == "/api/device") {
                device (message);
            } else if (method == "GET" && path == "/api/displays") {
                displays (message);
            } else if (method == "POST" && path == "/api/offer") {
                yield offer (message, trusted);
            } else if (method == "DELETE" && path.has_prefix ("/api/sessions/")) {
                if (session != null && path == "/api/sessions/" + session.id) {
                    yield session.stop ("The viewer left");
                }
                ok (message);
            } else if (path == "/api/clipboard" && (method == "GET" || method == "POST")) {
                yield clipboard (message);
            } else {
                fail (message, 404, "No such thing.");
            }
            done ();
        }

        private void device (Soup.ServerMessage message) {
            var builder = new Json.Builder ();
            builder.begin_object ();
            builder.set_member_name ("service").add_string_value ("orbylis-porthole");
            builder.set_member_name ("name").add_string_value (Environment.get_host_name ());
            builder.set_member_name ("codecs").begin_array ();
            foreach (var codec in Media.available ()) {
                builder.add_string_value (codec);
            }
            builder.end_array ();
            builder.end_object ();
            reply (message, 200, builder);
        }

        /* One screen: a new one, made to fit the viewer. The computer's own monitors show nothing meanwhile. */
        private void displays (Soup.ServerMessage message) {
            var builder = new Json.Builder ();
            builder.begin_array ().begin_object ();
            builder.set_member_name ("id").add_string_value ("virtual");
            builder.set_member_name ("name").add_string_value (Environment.get_host_name ());
            builder.set_member_name ("primary").add_boolean_value (true);
            builder.set_member_name ("isVirtual").add_boolean_value (true);
            builder.end_object ().end_array ();
            reply (message, 200, builder);
        }

        private static async bool has_shell () throws Error {
            var bus = yield Bus.get (BusType.SESSION);
            var reply = yield bus.call ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                        "NameHasOwner", new Variant ("(s)", "org.orbylis.gala"),
                                        new VariantType ("(b)"), DBusCallFlags.NONE, -1);
            return reply.get_child_value (0).get_boolean ();
        }

        /* For a paired computer arriving while this person is signed out; hostd does it for a password sign-in */
        private static async void ensure_desktop () throws Error {
            if (yield has_shell ()) {
                return;
            }
            var start = new Subprocess (SubprocessFlags.STDERR_SILENCE, "systemctl", "--no-ask-password", "start",
                                        "orbylis-porthole-session@%s.service".printf (Environment.get_user_name ()));
            yield start.wait_check_async ();
            for (var i = 0; i < 60; i++) {
                if (yield has_shell ()) {
                    return;
                }
                Timeout.add (500, ensure_desktop.callback);
                yield;
            }
            throw new IOError.TIMED_OUT ("The desktop did not start.");
        }

        private async void offer (Soup.ServerMessage message, bool trusted) {
            var body = body_of (message);
            if (body == null || body.get_string_member_with_default ("sdp", "") == "") {
                fail (message, 400, "An offer is needed.");
                return;
            }
            var request = new Request ();
            request.offer = body.get_string_member ("sdp");
            request.trusted = trusted;
            var width = body.get_int_member_with_default ("maxWidth", 1920);
            var height = body.get_int_member_with_default ("maxHeight", 1080);
            request.width = (int) width.clamp (640, 7680) & ~1;
            request.height = (int) height.clamp (480, 4320) & ~1;
            request.fps = (int) body.get_int_member_with_default ("fps", 60).clamp (30, 240);
            request.scale = body.get_double_member_with_default ("scale", 1.0).clamp (1.0, 4.0);
            request.audio = body.get_boolean_member_with_default ("audio", true);
            request.hdr = body.get_boolean_member_with_default ("hdr", false);

            if (session != null) {
                yield session.stop ("replaced");
            }
            var next = new Session (test);
            session = next;
            next.ended.connect (on_session_ended);
            try {
                if (!test) {
                    yield ensure_desktop ();
                }
                var answer = yield next.start (request);
                var builder = new Json.Builder ();
                builder.begin_object ();
                builder.set_member_name ("sessionID").add_string_value (next.id);
                builder.set_member_name ("sdp").add_string_value (answer);
                builder.set_member_name ("hdr").add_boolean_value (next.hdr);
                builder.end_object ();
                reply (message, 200, builder);
            } catch (Error e) {
                warning ("Could not start a session: %s", e.message);
                yield next.stop (e.message);
                fail (message, 500, e.message);
            }
        }

        private void on_session_ended (Session ended) {
            if (session == ended) {
                session = null;
            }
        }

        private async void clipboard (Soup.ServerMessage message) {
            if (session == null) {
                fail (message, 409, "Nobody is connected.");
                return;
            }
            try {
                if (message.get_method () == "GET") {
                    var text = yield session.read_clipboard ();
                    var builder = new Json.Builder ();
                    builder.begin_object ().set_member_name ("text").add_string_value (text).end_object ();
                    reply (message, 200, builder);
                } else {
                    var body = body_of (message);
                    if (body == null) {
                        fail (message, 400, "Nothing to copy.");
                        return;
                    }
                    yield session.offer_clipboard (body.get_string_member_with_default ("text", ""));
                    ok (message);
                }
            } catch (Error e) {
                fail (message, 500, e.message);
            }
        }
    }
}

int main (string[] args) {
    Gst.init (ref args);
    string? path = null;
    var test = false;
    var trusted = false;
#if PORTHOLE_TEST
    for (var i = 1; i < args.length; i++) {
        if (args[i] == "--test-socket" && i + 1 < args.length) {
            /* For tests only: no switch, no peer check, no Gala required */
            path = args[++i];
            test = true;
        } else if (args[i] == "--test-trusted") {
            trusted = true;
        }
    }
#endif

    var server = (Soup.Server) Object.new (typeof (Soup.Server));
    var api = new PortholeHost.Api (server, test);
    api.test_trusted = trusted;
    try {
        if (path != null) {
            FileUtils.unlink (path);
            server.listen (new UnixSocketAddress (path), (Soup.ServerListenOptions) 0);
        } else if (Environment.get_variable ("LISTEN_FDS") == "1") {
            /* systemd holds the socket and starts us for the first caller */
            server.listen_socket (new Socket.from_fd (3), (Soup.ServerListenOptions) 0);
        } else {
            printerr ("Started by orbylis-porthole-agent.socket, not by hand\n");
            return 2;
        }
    } catch (Error e) {
        printerr ("%s\n", e.message);
        return 1;
    }
    var loop = new MainLoop ();
#if PORTHOLE_TEST
    /* A test ends it: by returning, so that what ran is recorded for coverage */
    Unix.signal_add (Posix.Signal.TERM, () => {
        loop.quit ();
        return Source.REMOVE;
    });
#endif
    loop.run ();
    return 0;
}
