/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/**
 * orbylis-porthole-hostd: runs while Remote Control is turned on. It listens on this computer's Tailscale addresses
 * only, so nothing off the tailnet can reach it.
 */
namespace PortholeHost {
    public class Listener : Object {
        private const uint16 PORT = 7444;
        private const string CERTIFICATE = "cert.pem";
        private const string KEY = "key.pem";

        private Soup.Server? server = null;
        private Api api;
        private TlsCertificate certificate;
        private string listening = "";
        public string[] fixed_addresses = {};
        public uint16 port = PORT;

        public Listener (Api api, string state) throws Error {
            this.api = api;
            var cert = Path.build_filename (state, CERTIFICATE);
            var key = Path.build_filename (state, KEY);
            if (!FileUtils.test (cert, FileTest.EXISTS) || !FileUtils.test (key, FileTest.EXISTS)) {
                /* Its own, for as long as the computer: the viewer remembers it the first time */
                var process = new Subprocess (SubprocessFlags.STDERR_SILENCE, "openssl", "req", "-x509", "-newkey", "ec",
                                              "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "3650",
                                              "-subj", "/CN=" + Environment.get_host_name (),
                                              "-keyout", key, "-out", cert);
                process.wait_check ();
            }
            certificate = new TlsCertificate.from_files (cert, key);
        }

        private string[] addresses () {
            if (fixed_addresses.length > 0) {
                return fixed_addresses;
            }
            try {
                var process = new Subprocess (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE,
                                              "tailscale", "ip");
                string output;
                process.communicate_utf8 (null, null, out output, null);
                string[] found = {};
                if (process.get_successful ()) {
                    foreach (unowned var line in output.split ("\n")) {
                        if (line.strip () != "") {
                            found += line.strip ();
                        }
                    }
                }
                return found;
            } catch (Error e) {
                debug ("%s", e.message);
                return {};
            }
        }

        /* Follows the tailnet: it may come up after us, or change */
        public bool update () {
            var wanted = addresses ();
            var joined = string.joinv (" ", wanted);
            if (joined == listening) {
                return Source.CONTINUE;
            }
            if (server != null) {
                server.disconnect ();
                server = null;
            }
            listening = "";
            if (wanted.length == 0) {
                return Source.CONTINUE;
            }
            var next = (Soup.Server) Object.new (typeof (Soup.Server), "tls-certificate", certificate);
            api.attach (next);
            try {
                foreach (unowned var address in wanted) {
                    next.listen (new InetSocketAddress.from_string (address, port), Soup.ServerListenOptions.HTTPS);
                }
                server = next;
                listening = joined;
                message ("Listening on %s, port %u", joined, port);
            } catch (Error e) {
                warning ("%s", e.message);
                next.disconnect ();
            }
            return Source.CONTINUE;
        }
    }
}

int main (string[] args) {
    var state = "/var/lib/orbylis-porthole";
    var run = "/run/orbylis-porthole";
    var sessions = new PortholeHost.Sessions ();
    var api = new PortholeHost.Api (sessions);
    string[] addresses = {};
    uint16 port = 7444;

    /* The options are for tests; the service is started with none */
    for (var i = 1; i + 1 < args.length; i += 2) {
        if (args[i] == "--check-owner") {
            sessions.check_owner = args[i + 1] != "no";
        } else if (args[i] == "--listen") {
            addresses += args[i + 1];
        } else if (args[i] == "--port") {
            port = (uint16) int.parse (args[i + 1]);
        } else if (args[i] == "--state") {
            state = args[i + 1];
        } else if (args[i] == "--run") {
            run = args[i + 1];
        } else if (args[i] == "--agent-socket") {
            sessions.socket_override = args[i + 1];
        } else if (args[i] == "--pam-service") {
            api.pam_service = args[i + 1];
        }
    }

    var loop = new MainLoop ();
    try {
        var listener = new PortholeHost.Listener (api, state);
        listener.fixed_addresses = addresses;
        listener.port = port;
        if (sessions.socket_override == null) {
            sessions.watch.begin ((object, result) => {
                try {
                    sessions.watch.end (result);
                } catch (Error e) {
                    warning ("%s", e.message);
                }
            });
        }
        /* While this is there, the agents answer */
        var on = Path.build_filename (run, "on");
        FileUtils.set_contents (on, "");
        FileUtils.chmod (on, 0644);
        FileUtils.chmod (run, 0755);
        listener.update ();
        Timeout.add_seconds (10, listener.update);
        Unix.signal_add (Posix.Signal.TERM, () => {
            FileUtils.unlink (on);
            loop.quit ();
            return Source.REMOVE;
        });
    } catch (Error e) {
        printerr ("%s\n", e.message);
        return 1;
    }
    loop.run ();
    return 0;
}
