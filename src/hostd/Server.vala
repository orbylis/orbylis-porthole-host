/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/**
 * The HTTPS face of Remote Control for computers that are not paired: it lists who can sign in, checks a password,
 * and hands the signed-in viewer's requests to that person's agent. Nothing else is reachable without a password.
 */
namespace PortholeHost {
    /* Keeps PAM's handle for as long as the sign-in lasts */
    private class SignedIn : Object {
        private Porthole.Login login;

        public SignedIn (owned Porthole.Login login) {
            this.login = (owned) login;
        }
    }

    public class Api : Object {
        private const int CHECKING_AT_ONCE = 4;

        private Sessions sessions;
        private Limits limits = new Limits ();
        private Tokens tokens = new Tokens ();
        private int checking = 0;
        private string device_id;
        public string pam_service = "orbylis-porthole";

        public Api (Sessions sessions) {
            this.sessions = sessions;
            var machine = "";
            try {
                FileUtils.get_contents ("/etc/machine-id", out machine);
            } catch (Error e) {
                debug ("%s", e.message);
            }
            /* The machine id itself is not to be given away */
            device_id = Checksum.compute_for_string (ChecksumType.SHA256, "porthole " + machine.strip ())
                            .substring (0, 32);
        }

        public void attach (Soup.Server server) {
            server.add_handler ("/api", (server, message, path, query) => {
                message.pause ();
                handle.begin (message, path, (object, result) => {
                    handle.end (result);
                    message.unpause ();
                });
            });
        }

        private static int64 now () {
            return get_monotonic_time () / 1000000;
        }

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

        /* The people who can sign in: real accounts with a shell */
        public static Posix.uid_t uid_of (string user) {
            unowned var entry = Posix.getpwnam (user);
            if (entry == null || !is_person (entry)) {
                return 0;
            }
            return entry.pw_uid;
        }

        private static bool is_person (Posix.Passwd entry) {
            /* 60001 to 60513 are systemd-homed's */
            return entry.pw_uid >= 1000 && entry.pw_uid <= 60513 && !entry.pw_shell.has_suffix ("nologin")
                   && !entry.pw_shell.has_suffix ("false");
        }

        private async void handle (Soup.ServerMessage message, string path) {
            unowned var method = message.get_method ();
            var address = message.get_remote_host () ?? "";

            /* A web page elsewhere must not be able to act with a browser's cookie */
            if (method != "GET") {
                var origin = message.get_request_headers ().get_one ("Origin");
                var host = message.get_request_headers ().get_one ("Host");
                if (origin == null || host == null || origin != "https://" + host) {
                    fail (message, 403, "Not from here.");
                    return;
                }
            }

            if (method == "GET" && path == "/api/auth-info") {
                about (message, true);
            } else if (method == "GET" && path == "/api/device") {
                about (message, false);
            } else if (method == "GET" && path == "/api/users") {
                users (message);
            } else if (method == "POST" && path == "/api/auth") {
                yield sign_in (message, address);
            } else {
                var token = bearer (message, address);
                if (token == null) {
                    fail (message, 401, "Sign in first.");
                } else {
                    yield pass_on (message, method, path, token);
                }
            }
        }

        private void about (Soup.ServerMessage message, bool methods) {
            var builder = new Json.Builder ();
            builder.begin_object ();
            builder.set_member_name ("deviceId").add_string_value (device_id);
            builder.set_member_name ("name").add_string_value (Environment.get_host_name ());
            builder.set_member_name ("service").add_string_value ("orbylis-porthole");
            if (methods) {
                builder.set_member_name ("methods").begin_array ().add_string_value ("password").end_array ();
            }
            builder.end_object ();
            reply (message, 200, builder);
        }

        private void users (Soup.ServerMessage message) {
            var builder = new Json.Builder ();
            builder.begin_object ().set_member_name ("users").begin_array ();
            Posix.setpwent ();
            unowned Posix.Passwd? entry;
            while ((entry = Posix.getpwent ()) != null) {
                if (is_person (entry)) {
                    /* Kept: an element of a temporary array is gone before it is used */
                    var fields = entry.pw_gecos.split (",");
                    unowned var full = fields.length > 0 ? fields[0] : "";
                    builder.begin_object ();
                    builder.set_member_name ("name").add_string_value (entry.pw_name);
                    builder.set_member_name ("fullName").add_string_value (full.validate () ? full : "");
                    builder.end_object ();
                }
            }
            Posix.endpwent ();
            builder.end_array ().end_object ();
            reply (message, 200, builder);
        }

        private Json.Object? body_of (Soup.ServerMessage message) {
            var bytes = message.get_request_body ().flatten ();
            if (bytes.get_size () == 0 || bytes.get_size () > 16 * 1024) {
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

        private async void sign_in (Soup.ServerMessage message, string address) {
            var body = body_of (message);
            var user = body == null ? "" : body.get_string_member_with_default ("user", "");
            var password = body == null ? "" : body.get_string_member_with_default ("password", "");
            if (user == "" || password == "" || user.length > 256) {
                fail (message, 400, "A user name and a password are needed.");
                return;
            }
            if (!limits.may_try (address, user, now ()) || checking >= CHECKING_AT_ONCE) {
                fail (message, 429, "Too many tries. Wait fifteen minutes.");
                return;
            }
            limits.tried (address, user, now ());
            var uid = (uint) uid_of (user);

            string? problem = null;
            Porthole.Login? login = null;
            checking++;
            SourceFunc resume = sign_in.callback;
            new Thread<void> ("pam", () => {
                /* Someone who cannot sign in is asked of PAM all the same, so that the answer takes as long */
                login = Porthole.Login.open (pam_service, user, password, address, out problem);
                Idle.add ((owned) resume);
            });
            yield;
            checking--;

            if (login == null || uid == 0) {
                GLib.message ("Refused a sign-in as %s from %s", user, address);
                fail (message, 401, problem ?? "That user name and password do not match.");
                return;
            }
            limits.succeeded (address, user);
            GLib.message ("%s signed in from %s", user, address);

            var secret = new uint8[32];
            var random = FileStream.open ("/dev/urandom", "rb");
            if (random == null || random.read (secret) != secret.length) {
                fail (message, 500, "No randomness.");
                return;
            }
            var hex = new StringBuilder ();
            foreach (var byte in secret) {
                hex.append_printf ("%02x", byte);
            }
            tokens.add (hex.str, user, uid, address, new SignedIn ((owned) login), now ());
            message.get_response_headers ().append (
                "Set-Cookie", "tr_sess=%s; Path=/; Secure; HttpOnly; SameSite=Strict".printf (hex.str));
            var builder = new Json.Builder ();
            builder.begin_object ().set_member_name ("ok").add_boolean_value (true).end_object ();
            reply (message, 200, builder);
        }

        private Token? bearer (Soup.ServerMessage message, string address) {
            var header = message.get_request_headers ().get_list ("Cookie") ?? "";
            foreach (unowned var part in header.split (";")) {
                var pair = part.strip ();
                if (pair.has_prefix ("tr_sess=")) {
                    return tokens.find (pair.substring (8), address, now ());
                }
            }
            return null;
        }

        private async void pass_on (Soup.ServerMessage message, string method, string path,
                                    Token token) {
            var known = (method == "GET" && (path == "/api/displays" || path == "/api/clipboard"))
                        || (method == "POST" && (path == "/api/offer" || path == "/api/clipboard"))
                        || (method == "DELETE" && Regex.match_simple ("^/api/sessions/[0-9a-f-]+$", path));
            if (!known) {
                fail (message, 404, "No such thing.");
                return;
            }
            try {
                if (method != "DELETE") {
                    yield sessions.ensure (token.user, token.uid);
                }
                var body = message.get_request_body ().flatten ();
                if (body.get_size () > 8 * 1024 * 1024) {
                    fail (message, 413, "Too much.");
                    return;
                }
                Bytes answer;
                var status = yield sessions.forward (token.uid, method, path, body, out answer);
                message.set_status (status, null);
                message.set_response ("application/json", Soup.MemoryUse.COPY, answer.get_data ());
            } catch (Error e) {
                warning ("%s for %s: %s", path, token.user, e.message);
                fail (message, 502, e.message);
            }
        }
    }
}
