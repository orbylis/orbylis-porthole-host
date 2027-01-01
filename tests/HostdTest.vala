/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* hostd itself, asked over HTTPS as a viewer would, with a stand-in agent, logind, systemd and Tailscale. The people
 * and PAM are fake-system.c's. No root. */

const string LOGIN1 = "org.freedesktop.login1";
const string LOGIN1_PATH = "/org/freedesktop/login1";

const uint ADA = 59999;

/* What logind says of one session */
[DBus (name = "org.freedesktop.login1.Session")]
public class Logged : Object {
    private uint uid;
    private string place;
    private string path;

    [DBus (signature = "(uo)")]
    public Variant user { owned get { return new Variant ("(uo)", uid, path); } }
    [DBus (signature = "(so)")]
    public Variant seat { owned get { return new Variant ("(so)", place, path); } }
    [DBus (name = "Type")]
    public string kind { owned get; set; }
    public string state { owned get; set; default = "active"; }

    public Logged (uint uid, string seat, string type, string path) {
        this.uid = uid;
        this.place = seat;
        this.kind = type;
        this.path = path;
    }

    [DBus (visible = false)]
    public void add_to (VariantBuilder list) {
        list.add ("(susso)", "c", uid, "someone", place, path);
    }
}

[DBus (name = "org.freedesktop.login1.Manager")]
public class Logind : Object {
    private HashTable<string, Logged> sessions = new HashTable<string, Logged> (str_hash, str_equal);
    private DBusConnection bus;
    public int listed { get; private set; }

    [DBus (visible = false)]
    public void serve (DBusConnection connection) throws Error {
        bus = connection;
        bus.register_object (LOGIN1_PATH, this);
        Bus.own_name_on_connection (bus, LOGIN1, BusNameOwnerFlags.NONE);
    }

    [DBus (signature = "a(susso)")]
    public Variant list_sessions () throws Error {
        listed++;
        var list = new VariantBuilder (new VariantType ("a(susso)"));
        sessions.foreach ((path, logged) => logged.add_to (list));
        return list.end ();
    }

    [DBus (visible = false)]
    public void add (string name, uint uid, string seat, string type) throws Error {
        var path = LOGIN1_PATH + "/session/" + name;
        var logged = new Logged (uid, seat, type, path);
        sessions[path] = logged;
        bus.register_object (path, logged);
    }

    [DBus (visible = false)]
    public void announce (string name) throws Error {
        bus.emit_signal (null, LOGIN1_PATH, LOGIN1 + ".Manager", "SessionNew",
                         new Variant ("(so)", name, LOGIN1_PATH + "/session/" + name));
    }
}

class Hostd {
    public string url;
    public string run;
    public Subprocess process;

    public Hostd (string program, string folder, string[] options, bool listen = true) throws Error {
        var listener = new SocketListener ();
        var port = listener.add_any_inet_port (null);
        listener.close ();
        url = "https://127.0.0.1:%u".printf (port);
        run = DirUtils.make_tmp ("porthole-run-XXXXXX");
        string[] argv = { program, "--port", port.to_string (), "--state", folder, "--run", run };
        if (listen) {
            argv += "--listen";
            argv += "127.0.0.1";
        }
        foreach (unowned var option in options) {
            argv += option;
        }
        process = new Subprocess.newv (argv, SubprocessFlags.NONE);
        var on = Path.build_filename (run, "on");
        wait_for (() => FileUtils.test (on, FileTest.EXISTS), "hostd to start");
        if (listen) {
            wait_for (() => answers (port), "hostd to listen");
        }
    }

    public static bool answers (uint16 port) {
        try {
            new SocketClient ().connect_to_host ("127.0.0.1", port).close ();
            return true;
        } catch (Error e) {
            return false;
        }
    }

    public void stop () {
        process.send_signal (Posix.Signal.TERM);
        assert (finish (process) == 0);
        /* The agents stop answering */
        var on = Path.build_filename (run, "on");
        assert (!FileUtils.test (on, FileTest.EXISTS));
        DirUtils.remove (run);
    }

    public HashTable<string, string> headers (string? cookie = null) {
        var headers = new HashTable<string, string> (str_hash, str_equal);
        headers["Origin"] = url;
        if (cookie != null) {
            headers["Cookie"] = "other=1; " + cookie;
        }
        return headers;
    }

    public Answer sign_in (Soup.Session http, string user, string password) {
        return request (http, "POST", url + "/api/auth", "{\"user\": \"%s\", \"password\": \"%s\"}".printf (user, password),
                        headers ());
    }

    /* The cookie of a sign-in that has to work */
    public string cookie (Soup.Session http, string password) {
        var answer = sign_in (http, "ada", password);
        assert (answer.status == 200);
        var set = answer.headers.get_one ("Set-Cookie");
        assert ("Secure; HttpOnly; SameSite=Strict" in set);
        return set.split (";")[0];
    }
}

/* A command on PATH that notes how it was called; `then` is the rest of the script */
void script (string folder, string name, string then) throws Error {
    var path = Path.build_filename (folder, name);
    FileUtils.set_contents (path, "#!/bin/sh\necho \"%s $*\" >> \"%s/calls\"\n%s\n".printf (name, folder, then));
    FileUtils.chmod (path, 0755);
}

string calls (string folder) {
    string text = "";
    try {
        FileUtils.get_contents (Path.build_filename (folder, "calls"), out text);
    } catch (Error e) {
        debug ("%s", e.message);
    }
    return text;
}

void test_public (Hostd hostd, Soup.Session http) {
    var answer = request (http, "GET", hostd.url + "/api/auth-info");
    assert (answer.status == 200);
    var info = answer.json ();
    assert (info.get_string_member ("service") == "orbylis-porthole");
    assert (info.get_array_member ("methods").get_string_element (0) == "password");
    assert (info.get_string_member ("deviceId").length == 32);

    answer = request (http, "GET", hostd.url + "/api/device");
    assert (answer.status == 200 && !answer.json ().has_member ("methods"));

    /* The people with a shell, and no others */
    var users = request (http, "GET", hostd.url + "/api/users").json ().get_array_member ("users");
    assert (users.get_length () == 2);
    assert (users.get_object_element (0).get_string_member ("name") == "ada");
    assert (users.get_object_element (0).get_string_member ("fullName") == "Ada Lovelace");

    assert (request (http, "GET", hostd.url + "/api/displays").status == 401);
    assert (request (http, "GET", hostd.url + "/api/displays", null, hostd.headers ("tr_sess=guess")).status == 401);
}

/* Run A: signed in, requests go on to the agent on `socket` */
void test_signed_in (string program, string folder, string socket, string password, Soup.Session http,
                     GenericArray<string> heard) throws Error {
    var hostd = new Hostd (program, folder, { "--agent-socket", socket, "--check-owner", "no" });
    test_public (hostd, http);

    /* A page elsewhere may not post */
    assert (request (http, "POST", hostd.url + "/api/auth", "{}").status == 403);
    var elsewhere = new HashTable<string, string> (str_hash, str_equal);
    elsewhere["Origin"] = "https://example.org";
    assert (request (http, "POST", hostd.url + "/api/auth", "{}", elsewhere).status == 403);

    foreach (unowned var body in new string[] { "{}", "nonsense", "[1]", "{\"user\": \"ada\"}" }) {
        assert (request (http, "POST", hostd.url + "/api/auth", body, hostd.headers ()).status == 400);
    }
    assert (hostd.sign_in (http, string.nfill (300, 'a'), password).status == 400);
    assert (hostd.sign_in (http, "ada", string.nfill (20000, 'a')).status == 400);

    var expired = hostd.sign_in (http, "expired", password);
    assert (expired.status == 401 && "expired" in expired.body);
    /* Right password, but not someone who may sign in */
    assert (hostd.sign_in (http, "service", password).status == 401);

    var signed = hostd.headers (hostd.cookie (http, password));
    var answer = request (http, "GET", hostd.url + "/api/displays", null, signed);
    assert (answer.status == 200 && answer.body == "{\"from\": \"agent\"}");
    assert (request (http, "GET", hostd.url + "/api/clipboard", null, signed).status == 200);
    assert (request (http, "POST", hostd.url + "/api/offer", "{\"sdp\": \"x\"}", signed).status == 200);
    assert (request (http, "DELETE", hostd.url + "/api/sessions/0a1b-2c", null, signed).status == 200);
    assert (heard.length == 4);
    assert (heard[0] == "GET /api/displays " && heard[2] == "POST /api/offer {\"sdp\": \"x\"}");
    assert (heard[3] == "DELETE /api/sessions/0a1b-2c ");

    /* Nothing else of the agent's is reachable */
    assert (request (http, "GET", hostd.url + "/api/other", null, signed).status == 404);
    assert (request (http, "DELETE", hostd.url + "/api/sessions/..", null, signed).status == 404);
    assert (request (http, "POST", hostd.url + "/api/offer", string.nfill (9 * 1024 * 1024, ' '), signed).status == 413);
    assert (heard.length == 4);

    /* Only so many passwords are checked at once */
    var answered = 0;
    var refused = 0;
    var busy = 0;
    for (var i = 0; i < 6; i++) {
        var message = new Soup.Message ("POST", hostd.url + "/api/auth");
        message.request_headers.replace ("Origin", hostd.url);
        message.set_request_body_from_bytes ("application/json",
                                             new Bytes ("{\"user\": \"u%d\", \"password\": \"no\"}".printf (i).data));
        message.accept_certificate.connect (() => true);
        http.send_and_read_async.begin (message, Priority.DEFAULT, null, (object, result) => {
            try {
                http.send_and_read_async.end (result);
            } catch (Error e) {
                error ("%s", e.message);
            }
            answered++;
            refused += message.status_code == 401 ? 1 : 0;
            busy += message.status_code == 429 ? 1 : 0;
        });
    }
    wait_for (() => answered == 6, "six sign-ins");
    assert (refused + busy == 6 && refused > 0);
    assert (busy > 0);

    /* And so many failures lock the address out, even with the right one after */
    uint last = 0;
    for (var i = 0; i < 6; i++) {
        last = hostd.sign_in (http, "ada", "wrong").status;
    }
    assert (last == 429);
    assert (hostd.sign_in (http, "ada", password).status == 429);
    hostd.stop ();
}

/* The socket is not the person's own: hostd says nothing to it */
void test_not_theirs (string program, string folder, string socket, string password, Soup.Session http,
                      GenericArray<string> heard) throws Error {
    var hostd = new Hostd (program, folder, { "--agent-socket", socket });
    var before = heard.length;
    var answer = request (http, "GET", hostd.url + "/api/displays", null, hostd.headers (hostd.cookie (http, password)));
    assert (answer.status == 502 && "not theirs" in answer.body);
    assert (heard.length == before);
    hostd.stop ();
}

/* Run B: no agent socket given, so the person's desktop is looked for, and started if they have none */
void test_desktops (string program, string folder, string commands, string password, Soup.Session http,
                    Logind logind) throws Error {
    var hostd = new Hostd (program, folder, {});
    var signed = hostd.headers (hostd.cookie (http, password));

    /* None: systemd is asked for one, which here does not come */
    script (commands, "systemctl", "exit 1");
    var answer = request (http, "GET", hostd.url + "/api/displays", null, signed);
    assert (answer.status == 502 && "could not be started" in answer.body);
    assert ("systemctl start orbylis-porthole-session@ada.service" in calls (commands));

    /* It comes, the second time it is looked for; there is no agent behind it here */
    script (commands, "systemctl", "exit 0");
    script (commands, "busctl", "test -f %s/once && exit 0; touch %s/once; exit 1".printf (commands, commands));
    answer = request (http, "GET", hostd.url + "/api/displays", null, signed);
    assert (answer.status == 502);
    assert ("busctl --user --machine=ada@.host status org.orbylis.gala" in calls (commands));
    assert ("systemctl --user --machine=ada@.host start orbylis-porthole-agent.socket" in calls (commands));

    /* Someone else, and then they, sit down at the computer: only theirs gives way */
    logind.add ("c1", 12345, "seat0", "wayland");
    logind.add ("c2", ADA, "seat0", "wayland");
    logind.announce ("c1");
    logind.announce ("c9");
    settle ();
    assert (!("systemctl stop" in calls (commands)));
    logind.announce ("c2");
    wait_for (() => "systemctl stop orbylis-porthole-session@ada.service" in calls (commands), "the desktop to give way");

    /* They have a desktop now: none is started */
    FileUtils.unlink (Path.build_filename (commands, "calls"));
    answer = request (http, "GET", hostd.url + "/api/displays", null, signed);
    assert (answer.status == 502);
    assert (!("session@" in calls (commands)));
    /* Leaving needs no desktop */
    var listed = logind.listed;
    assert (request (http, "DELETE", hostd.url + "/api/sessions/ab", null, signed).status == 502);
    assert (logind.listed == listed);
    hostd.stop ();
}

/* Without --listen: on the tailnet's addresses, once it has any */
void test_tailnet (string program, string folder, string commands, Soup.Session http) throws Error {
    var addresses = Path.build_filename (commands, "addresses");
    FileUtils.set_contents (addresses, "");
    script (commands, "tailscale", "cat %s".printf (addresses));
    var hostd = new Hostd (program, folder, {}, false);
    var port = (uint16) int.parse (hostd.url.substring (hostd.url.last_index_of (":") + 1));
    assert (!Hostd.answers (port));
    FileUtils.set_contents (addresses, "127.0.0.1\n");
    wait_for (() => Hostd.answers (port), "hostd to follow the tailnet");
    assert (request (http, "GET", hostd.url + "/api/device").status == 200);
    assert ("tailscale ip" in calls (commands));
    hostd.stop ();
}

int main (string[] args) {
    if (Environment.find_program_in_path ("openssl") == null
        || Environment.find_program_in_path ("dbus-daemon") == null) {
        print ("Skipped: openssl and dbus-daemon are needed\n");
        return 77;
    }
    try {
        var folder = DirUtils.make_tmp ("porthole-hostd-XXXXXX");
        var commands = DirUtils.make_tmp ("porthole-bin-XXXXXX");
        var password = Uuid.string_random ();
        script (commands, "systemctl", "exit 0");
        script (commands, "busctl", "exit 0");
        Environment.set_variable ("PATH", commands + ":" + Environment.get_variable ("PATH"), true);
        Environment.set_variable ("PORTHOLE_TEST_PASSWORD", password, true);

        var dbus = new TestDBus (TestDBusFlags.NONE);
        dbus.up ();
        Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", dbus.get_bus_address (), true);
        var bus = Bus.get_sync (BusType.SESSION);
        /* Stopped at the end, which is not a reason to be killed */
        bus.exit_on_close = false;
        /* GIO takes this one for itself, to watch the network */
        var system = Bus.get_sync (BusType.SYSTEM);
        system.exit_on_close = false;
        var logind = new Logind ();
        logind.serve (bus);
        settle ();

        /* The agent: notes what it was asked */
        var socket = Path.build_filename (folder, "api.sock");
        var heard = new GenericArray<string> ();
        var agent = (Soup.Server) Object.new (typeof (Soup.Server));
        agent.add_handler (null, (server, message, path, query) => {
            var body = new StringBuilder ();
            var bytes = message.get_request_body ().flatten ();
            body.append_len ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
            heard.add ("%s %s %s".printf (message.get_method (), path, body.str));
            message.set_status (200, null);
            message.set_response ("application/json", Soup.MemoryUse.COPY, "{\"from\": \"agent\"}".data);
        });
        agent.listen (new UnixSocketAddress (socket), (Soup.ServerListenOptions) 0);

        var http = (Soup.Session) Object.new (typeof (Soup.Session), "max-conns-per-host", 8);
        test_signed_in (args[1], folder, socket, password, http, heard);
        test_not_theirs (args[1], folder, socket, password, http, heard);
        test_desktops (args[1], folder, commands, password, http, logind);
        test_tailnet (args[1], folder, commands, http);

        agent.disconnect ();
        dbus.stop ();
    } catch (Error e) {
        error ("%s", e.message);
    }
    return 0;
}
