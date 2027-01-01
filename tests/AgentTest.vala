/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 *
 * The agent's test build, run against stand-ins for Mutter, Gala, notifications and logind on a private bus.
 *   agent-test api AGENT       what it says over HTTP, needing no media server
 *   agent-test stream AGENT    a whole viewer: PipeWire with a test picture as the screen, and a webrtcbin that asks
 *                              for it, receives it and sends input back
 */

/* ---- Mutter ---- */

[DBus (name = "org.gnome.Mutter.RemoteDesktop.Session")]
public class FakeRemoteSession : Object {
    public string session_id { owned get; set; default = "test-session"; }

    public signal void closed ();
    public signal void selection_owner_changed (HashTable<string, Variant> options);
    public signal void selection_transfer (string mime_type, uint32 serial);

    /* Everything it was told, one line each */
    private StringBuilder heard = new StringBuilder ();
    private FakeStream stream;
    private uint32 node;
    private int pipe_read = -1;

    /* What is on "the computer's" clipboard */
    [DBus (visible = false)]
    public string clipboard = "copied over there";
    [DBus (visible = false)]
    public string written = "";

    [DBus (visible = false)]
    public void serve (FakeStream stream, uint32 node) {
        this.stream = stream;
        this.node = node;
    }

    [DBus (visible = false)]
    public bool got (string line) {
        return line + "\n" in heard.str;
    }

    [DBus (visible = false)]
    public string log () {
        return heard.str;
    }

    private void note (string line) {
        heard.append (line + "\n");
    }

    public void start () throws Error {
        note ("start");
        if (node != 0) {
            Idle.add (() => {
                stream.pipewire_stream_added (node);
                return Source.REMOVE;
            });
        }
    }

    public void stop () throws Error {
        note ("stop");
    }

    public void notify_keyboard_keycode (uint32 keycode, bool state) throws Error {
        note ("key %u %s".printf (keycode, state.to_string ()));
    }

    public void notify_keyboard_keysym (uint32 keysym, bool state) throws Error {
        note ("keysym %u %s".printf (keysym, state.to_string ()));
    }

    public void notify_pointer_button (int32 button, bool state) throws Error {
        note ("button %d %s".printf (button, state.to_string ()));
    }

    public void notify_pointer_axis (double dx, double dy, uint32 flags) throws Error {
        note ("axis %.1f %.1f".printf (dx, dy));
    }

    public void notify_pointer_motion_absolute (string stream_path, double x, double y) throws Error {
        note ("motion %.0f %.0f".printf (x, y));
    }

    public void enable_clipboard (HashTable<string, Variant> options) throws Error {
        note ("clipboard enabled");
    }

    public void set_selection (HashTable<string, Variant> options) throws Error {
        note ("selection " + options["mime-types"].get_strv ()[0]);
    }

    public UnixInputStream selection_read (string mime_type) throws Error {
        var fds = new int[2];
        Unix.open_pipe (fds, Posix.FD_CLOEXEC);
        assert (Posix.write (fds[1], clipboard.data, clipboard.length) == clipboard.length);
        Posix.close (fds[1]);
        return new UnixInputStream (fds[0], true);
    }

    public UnixOutputStream selection_write (uint32 serial) throws Error {
        var fds = new int[2];
        Unix.open_pipe (fds, Posix.FD_CLOEXEC);
        pipe_read = fds[0];
        return new UnixOutputStream (fds[1], true);
    }

    public void selection_write_done (uint32 serial, bool success) throws Error {
        var buffer = new uint8[256];
        var length = Posix.read (pipe_read, buffer, buffer.length - 1);
        Posix.close (pipe_read);
        buffer[length < 0 ? 0 : length] = 0;
        written = (string) buffer;
        note ("written %u %s".printf (serial, success.to_string ()));
    }
}

[DBus (name = "org.gnome.Mutter.ScreenCast.Stream")]
public class FakeStream : Object {
    [DBus (name = "PipeWireStreamAdded")]
    public signal void pipewire_stream_added (uint32 node_id);
}

[DBus (name = "org.gnome.Mutter.ScreenCast.Session")]
public class FakeCastSession : Object {
    public ObjectPath record_virtual (HashTable<string, Variant> properties) throws Error {
        assert (properties["is-platform"].get_boolean ());
        return new ObjectPath ("/org/gnome/Mutter/ScreenCast/Stream/1");
    }
}

[DBus (name = "org.gnome.Mutter.ScreenCast")]
public class FakeScreenCast : Object {
    public ObjectPath create_session (HashTable<string, Variant> properties) throws Error {
        assert (properties["remote-desktop-session-id"].get_string () == "test-session");
        return new ObjectPath ("/org/gnome/Mutter/ScreenCast/Session/1");
    }
}

[DBus (name = "org.gnome.Mutter.RemoteDesktop")]
public class FakeRemoteDesktop : Object {
    public ObjectPath create_session () throws Error {
        return new ObjectPath ("/org/gnome/Mutter/RemoteDesktop/Session/1");
    }
}

[DBus (name = "org.gnome.Mutter.DisplayConfig")]
public class FakeDisplayConfig : Object {
    [DBus (visible = false)]
    public string applied = "";

    public void get_current_state (
        out uint32 serial,
        [DBus (signature = "a((ssss)a(siiddada{sv})a{sv})")] out Variant monitors,
        [DBus (signature = "a(iiduba(ssss)a{sv})")] out Variant logical_monitors,
        [DBus (signature = "a{sv}")] out Variant properties) throws Error {
        serial = 7;
        monitors = new Variant.parsed (
            "[(('eDP-1', 'a', 'b', 'c'), @a(siiddada{sv}) [], @a{sv} {}),"
            + " (('Meta-0', 'a', 'b', 'c'), [('800x600@60', 800, 600, 60.0, 1.0, [1.0], @a{sv} {}),"
            + " ('640x480@60', 640, 480, 60.0, 1.0, [1.0, 1.5, 2.0], @a{sv} {})], @a{sv} {})]");
        logical_monitors = new Variant.array (new VariantType ("(iiduba(ssss)a{sv})"), {});
        properties = new Variant.array (new VariantType ("{sv}"), {});
    }

    public void apply_monitors_config (
        uint32 serial, uint32 method,
        [DBus (signature = "a(iiduba(ssa{sv}))")] Variant logical_monitors,
        [DBus (signature = "a{sv}")] Variant properties) throws Error {
        applied = "%u %s".printf (serial, logical_monitors.print (false));
    }
}

/* ---- The rest of the desktop ---- */

[DBus (name = "org.orbylis.gala.RemoteAccess")]
public class FakeShell : Object {
    public signal void porthole_local_input ();
    [DBus (visible = false)]
    public string said = "";

    public void set_porthole_client (bool connected, bool trusted) throws Error {
        said += "%s %s;".printf (connected.to_string (), trusted.to_string ());
    }
}

[DBus (name = "org.freedesktop.Notifications")]
public class FakeNotifications : Object {
    public signal void action_invoked (uint32 id, string action);

    [DBus (visible = false)]
    public uint32 shown = 0;
    [DBus (visible = false)]
    public uint32 closed = 0;

    public uint32 notify (string app_name, uint32 replaces_id, string app_icon, string summary, string body,
                          string[] actions, HashTable<string, Variant> hints, int32 timeout) throws Error {
        assert (actions[0] == "disconnect");
        return ++shown;
    }

    public void close_notification (uint32 id) throws Error {
        closed = id;
    }
}

[DBus (name = "org.freedesktop.login1.Manager")]
public class FakeLogind : Object {
    [DBus (visible = false)]
    public int inhibitors = 0;

    public UnixInputStream inhibit (string what, string who, string why, string mode) throws Error {
        var fds = new int[2];
        Unix.open_pipe (fds, Posix.FD_CLOEXEC);
        Posix.close (fds[1]);
        inhibitors++;
        return new UnixInputStream (fds[0], true);
    }
}

class Desktop {
    public FakeRemoteSession session = new FakeRemoteSession ();
    public FakeDisplayConfig display = new FakeDisplayConfig ();
    public FakeShell shell = new FakeShell ();
    public FakeNotifications notifications = new FakeNotifications ();
    public FakeLogind logind = new FakeLogind ();
    private FakeStream stream = new FakeStream ();

    public Desktop (DBusConnection bus, uint32 node) throws Error {
        session.serve (stream, node);
        bus.register_object ("/org/gnome/Mutter/RemoteDesktop", new FakeRemoteDesktop ());
        bus.register_object ("/org/gnome/Mutter/RemoteDesktop/Session/1", session);
        bus.register_object ("/org/gnome/Mutter/ScreenCast", new FakeScreenCast ());
        bus.register_object ("/org/gnome/Mutter/ScreenCast/Session/1", new FakeCastSession ());
        bus.register_object ("/org/gnome/Mutter/ScreenCast/Stream/1", stream);
        bus.register_object ("/org/gnome/Mutter/DisplayConfig", display);
        bus.register_object ("/org/orbylis/gala/RemoteAccess", shell);
        bus.register_object ("/org/freedesktop/Notifications", notifications);
        bus.register_object ("/org/freedesktop/login1", logind);
        foreach (unowned var name in new string[] {
            "org.gnome.Mutter.RemoteDesktop", "org.gnome.Mutter.ScreenCast", "org.gnome.Mutter.DisplayConfig",
            "org.orbylis.gala", "org.freedesktop.Notifications", "org.freedesktop.login1" }) {
            Bus.own_name_on_connection (bus, name, BusNameOwnerFlags.NONE);
        }
        settle ();
    }

    public void give_picture (uint32 node) {
        session.serve (stream, node);
    }
}

/* ---- The agent ---- */

class Agent {
    public Soup.Session http;
    public Subprocess process;

    public Agent (string program, string folder, bool trusted = false) throws Error {
        var socket = Path.build_filename (folder, "agent.sock");
        FileUtils.unlink (socket);
        string[] argv = { program, "--test-socket", socket };
        if (trusted) {
            argv += "--test-trusted";
        }
        process = new Subprocess.newv (argv, SubprocessFlags.NONE);
        wait_for (() => FileUtils.test (socket, FileTest.EXISTS), "the agent's socket");
        http = client (socket);
    }

    public static Soup.Session client (string socket) {
        return (Soup.Session) Object.new (typeof (Soup.Session),
                                          "remote-connectable", new UnixSocketAddress (socket));
    }

    public Answer ask (string method, string path, string? body = null) {
        return request (http, method, "http://porthole" + path, body);
    }

    public void stop () {
        process.send_signal (Posix.Signal.TERM);
        assert (finish (process) == 0);
    }
}

string offer_body (string sdp, int width = 640, int height = 480, double scale = 1.0) {
    var builder = new Json.Builder ();
    builder.begin_object ();
    builder.set_member_name ("sdp").add_string_value (sdp);
    builder.set_member_name ("maxWidth").add_int_value (width);
    builder.set_member_name ("maxHeight").add_int_value (height);
    builder.set_member_name ("scale").add_double_value (scale);
    builder.set_member_name ("hdr").add_boolean_value (true);
    builder.end_object ();
    return Json.to_string (builder.get_root (), false);
}

/* ---- HTTP only ---- */

void test_api (string program, string folder, DBusConnection bus) throws Error {
    /* Not started by hand */
    assert (finish (new Subprocess.newv ({ program }, SubprocessFlags.NONE)) == 2);
    assert (finish (new Subprocess.newv ({ program, "--test-socket", folder + "/no/such/folder" },
                                         SubprocessFlags.NONE)) == 1);

    /* As systemd starts it, with nothing of the test build asked for: Remote Control is off here, so nobody is let in */
    var path = Path.build_filename (folder, "activated.sock");
    var listening = new Socket (SocketFamily.UNIX, SocketType.STREAM, SocketProtocol.DEFAULT);
    listening.bind (new UnixSocketAddress (path), false);
    listening.listen ();
    var launcher = new SubprocessLauncher (SubprocessFlags.NONE);
    launcher.setenv ("LISTEN_FDS", "1", true);
    launcher.take_fd (Posix.dup (listening.fd), 3);
    var activated = launcher.spawnv ({ program });
    var answer = request (Agent.client (path), "GET", "http://porthole/api/device");
    assert (answer.status == 403);
    activated.send_signal (Posix.Signal.TERM);
    assert (finish (activated) == 0);
    listening.close ();

    /* A compositor that gives no picture */
    var desktop = new Desktop (bus, 0);
    var agent = new Agent (program, folder);

    answer = agent.ask ("GET", "/api/device");
    assert (answer.status == 200);
    assert (answer.json ().get_string_member ("service") == "orbylis-porthole");
    assert (answer.json ().has_member ("codecs"));
    answer = agent.ask ("GET", "/api/displays");
    assert (answer.status == 200 && "\"virtual\"" in answer.body);
    assert (agent.ask ("GET", "/api/nothing").status == 404);
    assert (agent.ask ("PUT", "/api/offer", "{}").status == 404);

    foreach (unowned var body in new string?[] { null, "nonsense", "[1]", "{}", "{\"sdp\": \"\"}" }) {
        assert (agent.ask ("POST", "/api/offer", body).status == 400);
    }
    assert (agent.ask ("POST", "/api/offer", string.nfill (9 * 1024 * 1024, ' ')).status == 400);

    assert (agent.ask ("GET", "/api/clipboard").status == 409);
    assert (agent.ask ("DELETE", "/api/sessions/none").status == 200);

    answer = agent.ask ("POST", "/api/offer", offer_body ("v=0\r\n"));
    assert (answer.status == 500 && "no picture" in answer.body);
    /* It was told someone came, before anything else, and that they went */
    assert (desktop.shell.said == "true false;false false;");

    /* Now with a picture, but offers that cannot be answered */
    desktop.give_picture (42);
    answer = agent.ask ("POST", "/api/offer", offer_body ("v=0\r\no=- 1 1 IN IP4 0.0.0.0\r\ns=-\r\nt=0 0\r\n"
        + "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 OPUS/48000/2\r\n"
        + "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 VP8/90000\r\n"));
    assert (answer.status == 500 && "No video format in common" in answer.body);
    assert (desktop.session.got ("clipboard enabled") && desktop.session.got ("stop"));
    assert (agent.ask ("GET", "/api/clipboard").status == 409);
    agent.stop ();
}

int main (string[] args) {
    assert (args.length == 3);
    try {
        var stream = args[1] == "stream";
        var folder = DirUtils.make_tmp ("porthole-agent-XXXXXX");
        if (Environment.find_program_in_path ("dbus-daemon") == null) {
            print ("Skipped: there is no dbus-daemon\n");
            return 77;
        }
        /* Nothing of the session the test is run from: its own PipeWire, if any */
        Environment.set_variable ("XDG_RUNTIME_DIR", folder, true);
        Environment.set_variable ("XDG_CONFIG_HOME", folder + "/config", true);
        Environment.set_variable ("XDG_STATE_HOME", folder + "/state", true);
        Environment.unset_variable ("PIPEWIRE_REMOTE");
        Environment.unset_variable ("PIPEWIRE_RUNTIME_DIR");
        Environment.unset_variable ("PULSE_SERVER");
        Gst.init (ref args);
        var missing = stream ? viewer_needs () : null;
        if (missing != null) {
            print ("Skipped: %s is not installed\n", missing);
            return 77;
        }

        var dbus = new TestDBus (TestDBusFlags.NONE);
        dbus.up ();
        /* up () unsets it */
        Environment.set_variable ("XDG_RUNTIME_DIR", folder, true);
        Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", dbus.get_bus_address (), true);
        var bus = Bus.get_sync (BusType.SESSION);
        /* Stopped at the end, which is not a reason to be killed */
        bus.exit_on_close = false;
        if (stream) {
            test_stream (args[2], folder, bus);
        } else {
            test_api (args[2], folder, bus);
        }
        dbus.stop ();
    } catch (Error e) {
        error ("%s", e.message);
    }
    return 0;
}
