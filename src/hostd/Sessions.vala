/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* Finding the desktop of someone who has signed in, or starting one with no screen, and passing requests to its
 * agent */
namespace PortholeHost {
    public class Sessions : Object {
        private const string HEADLESS = "orbylis-porthole-session@%s.service";
        private const int WAIT_SECONDS = 30;

        /* Users whose screenless desktop we started */
        private HashTable<uint, string> started = new HashTable<uint, string> (direct_hash, direct_equal);
        private DBusConnection? system = null;
        public string? socket_override = null;
        /* Only tests turn this off */
        public bool check_owner = true;

        public async void watch () throws Error {
            system = yield Bus.get (BusType.SYSTEM);
            /* Someone signing in at the screen takes over from their screenless desktop: there is room for only one */
            system.signal_subscribe (
                "org.freedesktop.login1", "org.freedesktop.login1.Manager", "SessionNew",
                "/org/freedesktop/login1", null, DBusSignalFlags.NONE,
                (connection, sender, path, iface, name, parameters) => {
                    give_way.begin (parameters.get_child_value (1).get_string ());
                });
        }

        private async Variant property (string path, string name) throws Error {
            var reply = yield system.call ("org.freedesktop.login1", path, "org.freedesktop.DBus.Properties", "Get",
                                           new Variant ("(ss)", "org.freedesktop.login1.Session", name),
                                           new VariantType ("(v)"), DBusCallFlags.NONE, -1);
            return reply.get_child_value (0).get_variant ();
        }

        private async void give_way (string path) {
            try {
                var user = yield property (path, "User");
                var seat = yield property (path, "Seat");
                var uid = user.get_child_value (0).get_uint32 ();
                if (seat.get_child_value (0).get_string () != "" && started.contains (uid)) {
                    yield run ({ "systemctl", "stop", HEADLESS.printf (started[uid]) });
                    started.remove (uid);
                }
            } catch (Error e) {
                debug ("%s", e.message);
            }
        }

        private async bool has_desktop (uint uid) throws Error {
            var reply = yield system.call ("org.freedesktop.login1", "/org/freedesktop/login1",
                                           "org.freedesktop.login1.Manager", "ListSessions", null,
                                           new VariantType ("(a(susso))"), DBusCallFlags.NONE, -1);
            foreach (var session in reply.get_child_value (0)) {
                if (session.get_child_value (1).get_uint32 () != uid) {
                    continue;
                }
                var path = session.get_child_value (4).get_string ();
                var type = (yield property (path, "Type")).get_string ();
                var state = (yield property (path, "State")).get_string ();
                if ((type == "wayland" || type == "x11") && state != "closing") {
                    return true;
                }
            }
            return false;
        }

        private static async bool run (string[] argv) {
            try {
                var process = new Subprocess.newv (argv, SubprocessFlags.STDOUT_SILENCE
                                                         | SubprocessFlags.STDERR_SILENCE);
                yield process.wait_async ();
                return process.get_successful ();
            } catch (Error e) {
                warning ("%s: %s", argv[0], e.message);
                return false;
            }
        }

        private static async void pause () {
            Timeout.add (500, pause.callback);
            yield;
        }

        public string socket_of (uint uid) {
            return socket_override ?? "/run/user/%u/orbylis-porthole/api.sock".printf (uid);
        }

        /* Leaves a desktop running for `user`, with their agent's socket listening */
        public async void ensure (string user, uint uid) throws Error {
            if (socket_override != null) {
                return;
            }
            if (!yield has_desktop (uid)) {
                if (!yield run ({ "systemctl", "start", HEADLESS.printf (user) })) {
                    throw new IOError.FAILED ("A desktop could not be started for %s.", user);
                }
                started[uid] = user;
                var there = false;
                for (var i = 0; i < WAIT_SECONDS * 2 && !there; i++) {
                    there = yield run ({ "busctl", "--user", "--machine=%s@.host".printf (user), "status",
                                         "org.orbylis.gala" });
                    if (!there) {
                        yield pause ();
                    }
                }
                if (!there) {
                    throw new IOError.TIMED_OUT ("The desktop did not start.");
                }
            }
            if (!FileUtils.test (socket_of (uid), FileTest.EXISTS)) {
                yield run ({ "systemctl", "--user", "--machine=%s@.host".printf (user), "start",
                             "orbylis-porthole-agent.socket" });
            }
        }

        /* One request to the person's agent. The socket is in their own folder, where they could put anything, so
         * whoever answers must be them: root's requests go to nobody else. */
        public async uint forward (uint uid, string method, string path, Bytes? body, out Bytes reply) throws Error {
            var client = new SocketClient () { timeout = 40 };
            var connection = yield client.connect_async (new UnixSocketAddress (socket_of (uid)));
            if (check_owner && connection.socket.get_credentials ().get_unix_user () != uid) {
                throw new IOError.PERMISSION_DENIED ("That socket is not theirs.");
            }
            var head = "%s %s HTTP/1.1\r\nHost: porthole\r\nConnection: close\r\n".printf (method, path);
            head += "Content-Type: application/json\r\nContent-Length: %zu\r\n\r\n".printf (
                body == null ? 0 : body.get_size ());
            yield connection.output_stream.write_all_async (head.data, Priority.DEFAULT, null, null);
            if (body != null && body.get_size () > 0) {
                yield connection.output_stream.write_all_async (body.get_data (), Priority.DEFAULT, null, null);
            }

            var received = new ByteArray ();
            var body_at = -1;
            size_t length = 0;
            while (received.len < 8 * 1024 * 1024) {
                var part = yield connection.input_stream.read_bytes_async (65536);
                if (part.get_size () == 0) {
                    break;
                }
                received.append (part.get_data ());
                if (body_at < 0) {
                    for (var i = 0; i + 3 < received.len; i++) {
                        if (received.data[i] == '\r' && received.data[i + 1] == '\n' && received.data[i + 2] == '\r'
                            && received.data[i + 3] == '\n') {
                            body_at = i + 4;
                            var headers = ((string) received.data[0 : body_at]).substring (0, body_at).down ();
                            var at = headers.index_of ("content-length:");
                            if (at >= 0) {
                                length = (size_t) int64.parse (headers.substring (at + 15).split ("\r\n")[0].strip ());
                            }
                            break;
                        }
                    }
                }
                if (body_at >= 0 && length > 0 && received.len >= body_at + length) {
                    break;
                }
            }
            if (body_at < 0 || received.len < 12) {
                throw new IOError.INVALID_DATA ("The desktop gave no answer.");
            }
            var status = (uint) int.parse (((string) received.data[9 : 12]).substring (0, 3));
            reply = new Bytes (received.data[body_at : received.len]);
            return status;
        }
    }
}
