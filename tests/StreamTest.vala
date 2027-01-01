/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 *
 * The streaming half of agent-test: a PipeWire of the test's own, a test picture on it where Mutter's virtual monitor
 * would be, and a viewer made of webrtcbin.
 */

/* What is not here, or null */
string? viewer_needs () {
    foreach (unowned var program in new string[] { "pipewire", "wireplumber", "pw-dump" }) {
        if (Environment.find_program_in_path (program) == null) {
            return program;
        }
    }
    foreach (unowned var element in new string[] { "webrtcbin", "nicesrc", "dtlsenc", "srtpenc", "pipewiresrc",
                                                  "pipewiresink", "videotestsrc", "opusenc", "rtpopuspay" }) {
        if (Gst.ElementFactory.find (element) == null) {
            return element;
        }
    }
    if (Gst.ElementFactory.find ("openh264enc") == null && Gst.ElementFactory.find ("x264enc") == null) {
        return "an H.264 encoder (openh264enc or x264enc)";
    }
    return null;
}

/* ---- The media server ---- */

class MediaServer {
    private Subprocess pipewire;
    private Subprocess wireplumber;
    private Gst.Element? screen = null;
    public uint32 node = 0;

    public MediaServer (string folder) throws Error {
        /* Somewhere for the sound to go, whose monitor the agent listens to */
        var config = folder + "/config/pipewire/pipewire.conf.d";
        DirUtils.create_with_parents (config, 0700);
        FileUtils.set_contents (config + "/test.conf",
            "context.objects = [ { factory = adapter args = { factory.name = support.null-audio-sink "
            + "node.name = test-speakers media.class = Audio/Sink audio.position = [ FL FR ] } } ]\n");
        pipewire = new Subprocess.newv ({ "pipewire" }, SubprocessFlags.NONE);
        wait_for (() => FileUtils.test (folder + "/pipewire-0", FileTest.EXISTS), "PipeWire");
        wireplumber = new Subprocess.newv ({ "wireplumber" }, SubprocessFlags.STDOUT_SILENCE);

        screen = Gst.parse_launch ("videotestsrc is-live=true pattern=ball ! "
            + "video/x-raw,format=BGRx,width=640,height=480,framerate=30/1 ! pipewiresink mode=provide "
            + "stream-properties=\"p,media.class=Video/Source,node.name=test-screen\"");
        screen.set_state (Gst.State.PLAYING);
        var end = get_monotonic_time () + 20 * 1000000;
        while (node == 0) {
            if (get_monotonic_time () > end) {
                error ("The test picture is not on PipeWire");
            }
            settle (300);
            node = find_node ("test-screen");
        }
    }

    private static uint32 find_node (string name) throws Error {
        var dump = new Subprocess.newv ({ "pw-dump" }, SubprocessFlags.STDOUT_PIPE);
        string text;
        dump.communicate_utf8 (null, null, out text, null);
        var parser = new Json.Parser ();
        parser.load_from_data (text);
        foreach (var element in parser.get_root ().get_array ().get_elements ()) {
            var object = element.get_object ();
            if (!object.has_member ("info") || object.get_null_member ("info")) {
                continue;
            }
            var info = object.get_object_member ("info");
            if (!info.has_member ("props")) {
                continue;
            }
            if (info.get_object_member ("props").get_string_member_with_default ("node.name", "") == name) {
                return (uint32) object.get_int_member ("id");
            }
        }
        return 0;
    }

    /* The screen goes away under whoever watches it */
    public void remove_screen () {
        if (screen != null) {
            screen.set_state (Gst.State.NULL);
            screen = null;
        }
    }

    public void stop () {
        remove_screen ();
        wireplumber.send_signal (Posix.Signal.TERM);
        finish_quietly (wireplumber);
        pipewire.send_signal (Posix.Signal.TERM);
        finish_quietly (pipewire);
    }

    private static void finish_quietly (Subprocess process) {
        finish (process);
    }
}

/* ---- The viewer ---- */

class Viewer {
    private Gst.Pipeline pipeline = new Gst.Pipeline (null);
    private Gst.Element webrtc = Gst.ElementFactory.make ("webrtcbin", null);
    private Gst.WebRTCDataChannel channel;
    /* Counted on GStreamer's threads */
    public int video = 0;
    public int audio = 0;
    private int opened = 0;
    private Mutex mutex = Mutex ();
    private StringBuilder words = new StringBuilder ();
    private int changes = 0;
    public string session = "";

    public bool open { get { return AtomicInt.get (ref opened) == 1; } }

    public Viewer (Agent agent, double scale = 1.0) throws Error {
        webrtc.set_property ("bundle-policy", Gst.WebRTCBundlePolicy.MAX_BUNDLE);
        pipeline.add (webrtc);
        webrtc.pad_added.connect (on_pad);
        pipeline.set_state (Gst.State.PLAYING);
        receive ("application/x-rtp,media=video,encoding-name=H264,payload=96,clock-rate=90000,"
                 + "packetization-mode=(string)1,profile-level-id=(string)42e01f");
        receive ("application/x-rtp,media=audio,encoding-name=OPUS,payload=111,clock-rate=48000,"
                 + "encoding-params=(string)2");
        Signal.emit_by_name (webrtc, "create-data-channel", "input", null, out channel);
        assert (channel != null);
        channel.on_open.connect (() => AtomicInt.set (ref opened, 1));
        channel.on_message_string.connect ((text) => {
            mutex.lock ();
            words.append (text + "\n");
            mutex.unlock ();
        });
        channel.on_message_data.connect ((data) => {
            if (data.get_size () == 6 && data.get_data ()[0] == 0x12) {
                AtomicInt.inc (ref changes);
            }
        });

        var promise = new Gst.Promise ();
        Signal.emit_by_name (webrtc, "create-offer", null, promise);
        assert (promise.wait () == Gst.PromiseResult.REPLIED);
        Gst.WebRTCSessionDescription offer;
        promise.get_reply ().get ("offer", typeof (Gst.WebRTCSessionDescription), out offer, null);
        var local = new Gst.Promise ();
        Signal.emit_by_name (webrtc, "set-local-description", offer, local);
        local.wait ();
        wait_for (() => {
            Gst.WebRTCICEGatheringState state;
            webrtc.get ("ice-gathering-state", out state);
            return state == Gst.WebRTCICEGatheringState.COMPLETE;
        }, "the viewer's addresses");
        Gst.WebRTCSessionDescription complete;
        webrtc.get ("local-description", out complete);

        var answer = agent.ask ("POST", "/api/offer", offer_body (complete.sdp.as_text (), 640, 480, scale));
        if (answer.status != 200) {
            error ("The offer got %u: %s", answer.status, answer.body);
        }
        session = answer.json ().get_string_member ("sessionID");
        /* H.264 is never HDR, whatever was asked */
        assert (!answer.json ().get_boolean_member ("hdr"));
        Gst.SDP.Message sdp;
        Gst.SDP.Message.new_from_text (answer.json ().get_string_member ("sdp"), out sdp);
        var remote = new Gst.Promise ();
        Signal.emit_by_name (webrtc, "set-remote-description",
                             new Gst.WebRTCSessionDescription (Gst.WebRTCSDPType.ANSWER, (owned) sdp), remote);
        remote.wait ();
    }

    private void receive (string caps) {
        Gst.WebRTCRTPTransceiver transceiver;
        Signal.emit_by_name (webrtc, "add-transceiver", Gst.WebRTCRTPTransceiverDirection.RECVONLY,
                             Gst.Caps.from_string (caps), out transceiver);
    }

    private void on_pad (Gst.Pad pad) {
        if (pad.direction != Gst.PadDirection.SRC) {
            return;
        }
        var media = pad.get_current_caps ().get_structure (0).get_string ("media");
        var sink = Gst.ElementFactory.make ("fakesink", null);
        sink.set ("signal-handoffs", true, "sync", false, "async", false);
        var video_pad = media == "video";
        Signal.connect_data (sink, "handoff", video_pad ? (Callback) on_video : (Callback) on_audio, this, null, 0);
        pipeline.add (sink);
        sink.sync_state_with_parent ();
        pad.link (sink.get_static_pad ("sink"));
    }

    private static void on_video (Gst.Element sink, Gst.Buffer buffer, Gst.Pad pad, Viewer self) {
        AtomicInt.inc (ref self.video);
    }

    private static void on_audio (Gst.Element sink, Gst.Buffer buffer, Gst.Pad pad, Viewer self) {
        AtomicInt.inc (ref self.audio);
    }

    public bool got_word (string word) {
        mutex.lock ();
        var found = word + "\n" in words.str;
        mutex.unlock ();
        return found;
    }

    public int clipboard_notes () {
        return AtomicInt.get (ref changes);
    }

    public void send (uint8[] data) {
        channel.send_data (new Bytes (data));
    }

    public void say (string word) {
        channel.send_string (word);
    }

    public void watching () {
        wait_for (() => open && AtomicInt.get (ref video) > 20, "the picture and the input channel", 40);
    }

    public void close () {
        pipeline.set_state (Gst.State.NULL);
    }
}

/* ---- Input, as the app sends it ---- */

uint8[] pointer (uint8 type, uint8 button, uint16 x, uint16 y) {
    return { type, 0, button, (uint8) x, (uint8) (x >> 8), (uint8) y, (uint8) (y >> 8), 0, 0, 0, 0 };
}

uint8[] wheel (uint8 flags, uint16 x, uint16 y, float dx, float dy) {
    var data = new uint8[15];
    data[0] = 0x04;
    data[2] = flags;
    data[3] = (uint8) x;
    data[4] = (uint8) (x >> 8);
    data[5] = (uint8) y;
    data[6] = (uint8) (y >> 8);
    Memory.copy (&data[7], &dx, 4);
    Memory.copy (&data[11], &dy, 4);
    return data;
}

uint8[] key (bool down, string code) {
    uint8[] data = { down ? 0x05 : 0x06, 0, 0, (uint8) code.length };
    foreach (var c in code.data) {
        data += c;
    }
    return data;
}

uint8[] text (string words) {
    uint8[] data = { 0x07, (uint8) words.length, (uint8) (words.length >> 8) };
    foreach (var c in words.data) {
        data += c;
    }
    return data;
}

void test_input (Viewer viewer, Desktop desktop) {
    /* Nonsense is let pass */
    viewer.send ({ 0x7f });
    viewer.send ({ 0x01, 0 });
    viewer.send ({ 0x02, 0 });
    viewer.send (pointer (0x02, 9, 0, 0));
    viewer.send ({ 0x04, 0 });
    viewer.send (wheel (0, 0, 0, float.INFINITY, 0));
    viewer.send ({ 0x05, 0, 0 });
    viewer.send (key (true, "NoSuchKey"));
    viewer.send ({ 0x07 });
    viewer.send ({ 0x07, 9, 0, 'a' });
    viewer.send ({ 0x07, 1, 0, 0xff });

    viewer.send ({ 0x01, 0, 0xff, 0xff, 0xff, 0xff, 0, 0, 0, 0 });
    viewer.send (pointer (0x02, 0, 0, 0));
    /* Held already: not said twice */
    viewer.send (pointer (0x02, 0, 0, 0));
    viewer.send (pointer (0x03, 0, 0, 0));
    viewer.send (pointer (0x02, 2, 0, 0));
    viewer.send (wheel (0x02, 0xffff, 0, 50, -100));
    viewer.send (key (true, "KeyA"));
    viewer.send (key (false, "KeyA"));
    viewer.send (key (true, "ShiftLeft"));
    viewer.send (key (true, "ArrowUp"));
    viewer.send (key (false, "ArrowUp"));
    viewer.send (text ("a\n\té€"));
    wait_for (() => desktop.session.got ("keysym %u false".printf (0x01000000 | 0x20ac)), "the input");
    var heard = desktop.session;
    assert (heard.got ("motion 639 479"));
    assert (heard.got ("button 272 true") && heard.got ("button 272 false") && heard.got ("button 273 true"));
    assert (heard.log ().split ("button 272 true").length == 2);
    assert (heard.got ("motion 639 0") && heard.got ("axis 10.0 -20.0"));
    assert (heard.got ("key 30 true") && heard.got ("key 30 false"));
    assert (heard.got ("key 42 true") && heard.got ("key 103 true") && heard.got ("key 103 false"));
    assert (heard.got ("keysym 97 true") && heard.got ("keysym 65293 true") && heard.got ("keysym 65289 true"));
    assert (heard.got ("keysym 233 true"));
    assert (!heard.got ("key 42 false"));
}

void owner_changed (Desktop desktop, string[] types, bool wrapped, bool mine = false) {
    var options = new HashTable<string, Variant> (str_hash, str_equal);
    var list = new Variant.strv (types);
    options["mime-types"] = wrapped ? new Variant.tuple ({ list }) : list;
    if (mine) {
        options["session-is-owner"] = new Variant.boolean (true);
    }
    desktop.session.selection_owner_changed (options);
}

string clipboard_of (Agent agent) {
    var answer = agent.ask ("GET", "/api/clipboard");
    assert (answer.status == 200);
    return answer.json ().get_string_member ("text");
}

void test_clipboard (Agent agent, Viewer viewer, Desktop desktop) {
    assert (clipboard_of (agent) == "");
    assert (agent.ask ("POST", "/api/clipboard", "nonsense").status == 400);

    /* From the viewer to the computer */
    assert (agent.ask ("POST", "/api/clipboard", "{\"text\": \"from here\"}").status == 200);
    wait_for (() => desktop.session.got ("selection text/plain;charset=utf-8"), "the selection");
    assert (clipboard_of (agent) == "from here");
    desktop.session.selection_transfer ("text/plain", 5);
    wait_for (() => desktop.session.got ("written 5 true"), "the text to be handed over");
    assert (desktop.session.written == "from here");

    /* From the computer: the viewer is told to fetch it */
    var notes = viewer.clipboard_notes ();
    owner_changed (desktop, { "text/plain" }, true);
    wait_for (() => viewer.clipboard_notes () == notes + 1, "word of the new clipboard");
    assert (clipboard_of (agent) == "copied over there");
    /* Nothing of ours to hand over any more */
    desktop.session.selection_transfer ("text/plain", 6);
    wait_for (() => desktop.session.got ("written 6 false"), "the refusal");

    owner_changed (desktop, { "image/png" }, false);
    settle ();
    assert (clipboard_of (agent) == "");
    owner_changed (desktop, { "text/plain" }, false, true);
    settle ();
    assert (viewer.clipboard_notes () == notes + 1);
    assert (clipboard_of (agent) == "");
}

void ended (Desktop desktop, string before) {
    wait_for (() => desktop.shell.said == before + "false true;", "the session to end");
}

void test_stream (string program, string folder, DBusConnection bus) throws Error {
    var media = new MediaServer (folder);
    var desktop = new Desktop (bus, media.node);
    var agent = new Agent (program, folder, true);

    /* A paired computer arrives, asking for a larger scale */
    var viewer = new Viewer (agent, 2.0);
    viewer.watching ();
    var connected_at = get_monotonic_time ();
    assert (desktop.shell.said == "true true;");
    wait_for (() => desktop.notifications.shown == 1 && desktop.logind.inhibitors == 1, "the notice and the lock");
    wait_for (() => AtomicInt.get (ref viewer.audio) > 5, "the sound", 40);
    viewer.say ("video-ready");
    viewer.say ("request-keyframe");
    viewer.say ("something else");
    test_input (viewer, desktop);
    test_clipboard (agent, viewer, desktop);
    wait_for (() => desktop.display.applied != "", "the screen to be set up");
    assert (desktop.display.applied.has_prefix ("7 ") && "2.0" in desktop.display.applied
            && "Meta-0" in desktop.display.applied);
    /* Long enough for the sender to look at how it is doing several times */
    wait_for (() => get_monotonic_time () > connected_at + 9 * 1000000, "some time to pass");

    assert (agent.ask ("DELETE", "/api/sessions/someone-else").status == 200);
    assert (desktop.shell.said == "true true;");
    assert (agent.ask ("DELETE", "/api/sessions/" + viewer.session).status == 200);
    ended (desktop, "true true;");
    /* Nothing stays held */
    assert (desktop.session.got ("key 42 false") && desktop.session.got ("button 273 false"));
    wait_for (() => desktop.notifications.closed == 1, "the notice to be taken back");
    assert (agent.ask ("GET", "/api/clipboard").status == 409);
    viewer.close ();

    /* A second viewer takes the first one's place */
    desktop.shell.said = "";
    var first = new Viewer (agent);
    first.watching ();
    var second = new Viewer (agent);
    wait_for (() => first.got_word ("session-replaced"), "word that it was replaced");
    second.watching ();
    first.close ();
    assert (desktop.shell.said == "true true;false true;true true;");

    /* Stop, pressed on the computer */
    var said = desktop.shell.said;
    desktop.session.closed ();
    ended (desktop, said);
    second.close ();

    /* Someone touches the computer's own keyboard or mouse: the viewer is told, and the session ends */
    desktop.shell.said = "";
    var taken = new Viewer (agent);
    taken.watching ();
    desktop.shell.porthole_local_input ();
    wait_for (() => taken.got_word ("session-taken-back"), "word that it was taken back");
    ended (desktop, "true true;");
    taken.close ();

    /* Disconnect, on the notification */
    desktop.shell.said = "";
    viewer = new Viewer (agent);
    viewer.watching ();
    wait_for (() => desktop.notifications.shown == 5, "the notice");
    desktop.notifications.action_invoked (1, "disconnect");
    desktop.notifications.action_invoked (5, "other");
    settle ();
    assert (desktop.shell.said == "true true;");
    desktop.notifications.action_invoked (5, "disconnect");
    ended (desktop, "true true;");
    viewer.close ();

    /* The picture is lost */
    desktop.shell.said = "";
    viewer = new Viewer (agent);
    viewer.watching ();
    media.remove_screen ();
    ended (desktop, "true true;");
    viewer.close ();

    agent.stop ();
    media.stop ();
}
