/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* The WebRTC side: the viewer offers, we answer with the screen and its sound. The codec is the best the viewer asked
 * for that this computer's graphics hardware encodes. */
namespace PortholeHost {
    private struct Codec {
        string name; /* as in SDP */
        string payloader;
        string[] encoders; /* best first */
        double weight; /* bits needed, against H.264 */
    }

    public class Media : Object {
        /* UDP ports for the media; the firewall service opens these */
        private const int FIRST_PORT = 47640;
        private const int LAST_PORT = 47699;
        /* How long a connection may stay broken before the session ends */
        private const int LOST_SECONDS = 15;

        private Gst.Pipeline pipeline = new Gst.Pipeline (null);
        private Gst.Element webrtc;
        private Gst.Element? audio = null;
        private Gst.Pad? video_out = null;
        private Gst.WebRTCDataChannel[] channels = {};
        private uint watch = 0;
        private uint lost = 0;
        private uint adapting = 0;
        private Gst.Element? video_encoder = null;
        private Gst.Element? hdr_capture = null;
        private int target_kbps = 0;
        private int current_kbps = 0;
        private double packets_sent = 0;
        private double packets_lost = 0;
        private int clean_rounds = 0;
        private bool stopped = false;

        public string codec { get; private set; default = ""; }
        /* The picture is 10 bit BT.2020 with the PQ curve. Its YUV matrix is BT.709, which is what NVENC converts RGB
         * with: a viewer that asked for HDR is told "hdr" in the reply and reads it so. */
        public bool hdr { get; private set; default = false; }
        public string encoder { get; private set; default = ""; }

        public signal void input (Bytes message);
        public signal void message (string text);
        public signal void ended (string why);

        private static Codec[] codecs () {
            return {
                { "AV1", "av1parse ! rtpav1pay", { "nvav1enc", "vaav1enc" }, 0.6 },
                { "H265", "h265parse config-interval=-1 ! rtph265pay config-interval=-1 aggregate-mode=zero-latency",
                  { "nvh265enc", "vah265enc", "vah265lpenc" }, 0.7 },
                { "H264", "h264parse config-interval=-1 ! rtph264pay config-interval=-1 aggregate-mode=zero-latency",
                  { "nvh264enc", "vah264enc", "vah264lpenc", "x264enc", "openh264enc" }, 1.0 },
            };
        }

        private static string? first_encoder (Codec codec) {
            foreach (unowned var part in codec.payloader.split (" ! ")) {
                if (Gst.ElementFactory.find (part.split (" ")[0]) == null) {
                    return null;
                }
            }
            foreach (unowned var name in codec.encoders) {
                if (Gst.ElementFactory.find (name) != null) {
                    return name;
                }
            }
            return null;
        }

        /* What this computer can send */
        public static string[] available () {
            string[] names = {};
            foreach (var codec in codecs ()) {
                if (first_encoder (codec) != null) {
                    names += codec.name;
                }
            }
            return names;
        }

        private static string settings (string encoder, int kbps) {
            if (encoder.has_prefix ("nv")) {
                return "tune=ultra-low-latency zerolatency=true rc-mode=cbr bframes=0 gop-size=-1 bitrate=%d".printf (kbps);
            }
            if (encoder.has_prefix ("va")) {
                return "rate-control=cbr target-usage=6 key-int-max=1024 bitrate=%d".printf (kbps);
            }
            if (encoder == "x264enc") {
                return "tune=zerolatency speed-preset=veryfast key-int-max=600 bitrate=%d".printf (kbps);
            }
            return "complexity=low rate-control=bitrate gop-size=600 bitrate=%d".printf (kbps * 1000);
        }

        /* The payload number the viewer gave `encoding` in this media section */
        private static int payload_of (Gst.SDP.Media media, string encoding) {
            for (uint i = 0;; i++) {
                unowned var value = media.get_attribute_val_n ("rtpmap", i);
                if (value == null) {
                    return -1;
                }
                var parts = value.split (" ", 2);
                if (parts.length == 2 && parts[1].up ().has_prefix (encoding + "/")) {
                    return int.parse (parts[0]);
                }
            }
        }

        /* The elements between the captured 10 bit picture and `encoder`, or null if it cannot take one */
        private static string? hdr_convert (string codec, string encoder) {
            if (codec == "H264") {
                return null;
            }
            if (encoder.has_prefix ("nv")) {
                return "";
            }
            if (encoder.has_prefix ("va")) {
                /* On the processor, with the same YUV matrix as NVENC. Intel's VA post-processor would not start in
                 * testing. */
                return "videoconvert n-threads=8 ! video/x-raw,format=P010_10LE,colorimetry=(string)2:3:14:7 ! ";
            }
            return null;
        }

        /* Builds the answer to `offer`, sending the PipeWire node's picture at the size and rate given */
        public async string answer (string offer, uint node, int width, int height, int fps, bool with_audio,
                                    bool software_capture_sink, bool want_hdr) throws Error {
            Gst.SDP.Message sdp;
            if (Gst.SDP.Message.new_from_text (offer, out sdp) != Gst.SDP.Result.OK) {
                throw new IOError.INVALID_DATA ("That is not an offer");
            }

            int video_line = -1, audio_line = -1, video_payload = -1, audio_payload = -1;
            Codec chosen = {};
            for (uint i = 0; i < sdp.medias_len (); i++) {
                unowned var media = sdp.get_media (i);
                if (media.get_media () == "video" && video_line < 0) {
                    foreach (var candidate in codecs ()) {
                        var payload = payload_of (media, candidate.name);
                        var found = first_encoder (candidate);
                        if (payload >= 0 && found != null) {
                            video_line = (int) i;
                            video_payload = payload;
                            chosen = candidate;
                            codec = candidate.name;
                            encoder = found;
                            break;
                        }
                    }
                } else if (media.get_media () == "audio" && audio_line < 0 && with_audio) {
                    audio_payload = payload_of (media, "OPUS");
                    if (audio_payload >= 0) {
                        audio_line = (int) i;
                    }
                }
            }
            if (video_line < 0) {
                throw new IOError.NOT_SUPPORTED ("No video format in common");
            }

            webrtc = Gst.ElementFactory.make ("webrtcbin", null);
            if (webrtc == null) {
                throw new IOError.NOT_SUPPORTED ("A media component is missing");
            }
            webrtc.set_property ("bundle-policy", Gst.WebRTCBundlePolicy.MAX_BUNDLE);
            Object ice;
            webrtc.get ("ice-agent", out ice);
            ice.set ("min-rtp-port", (uint) FIRST_PORT, "max-rtp-port", (uint) LAST_PORT);
            /* Never ask a router to open a port to this computer */
            Object nice;
            ice.get ("agent", out nice);
            nice.set ("upnp", false);
            pipeline.add (webrtc);
            webrtc.connect ("signal::on-data-channel", on_data_channel, this, null);
            /* Methods, not closures, wherever something this owns calls back into it: a closure holds its owner, and
             * the pipeline with its encoder would never be let go */
            webrtc.notify["connection-state"].connect (on_state_changed);
            webrtc.notify["ice-connection-state"].connect (on_state_changed);

            /* Until it is started it takes no descriptions */
            pipeline.set_state (Gst.State.READY);
            var description = new Gst.WebRTCSessionDescription (Gst.WebRTCSDPType.OFFER, (owned) sdp);
            yield apply ("set-remote-description", description);

            var kbps = (int) ((double) width * height * fps * 0.08 / 1000 * chosen.weight).clamp (6000, 100000);
            var convert = encoder.has_prefix ("nv") ? ""
                          : encoder == "openh264enc" ? "videoconvert ! video/x-raw,format=I420 ! "
                          : "videoconvert ! video/x-raw,format=NV12 ! ";
            var to_ten_bit = want_hdr ? hdr_convert (chosen.name, encoder) : null;
            hdr = to_ten_bit != null;
            var send = ("queue max-size-buffers=1 leaky=downstream name=first ! %s%s name=encoder %s ! %s pt=%d name=pay ! "
                        + "capsfilter caps=\"application/x-rtp,media=video,encoding-name=%s,payload=%d,clock-rate=90000\"").printf (
                           hdr ? to_ten_bit : convert, encoder, settings (encoder, kbps), chosen.payloader,
                           video_payload, chosen.name, video_payload);
            Gst.Element video;
            if (hdr) {
                var source = PortholeCapture.create (node, width, height, fps);
                if (source == null) {
                    throw new IOError.FAILED ("The screen could not be captured");
                }
                var rest = Gst.parse_bin_from_description (send, false);
                var bin = new Gst.Bin (null);
                bin.add_many (source, rest);
                hdr_capture = source;
                var first = ((Gst.Bin) rest).get_by_name ("first").get_static_pad ("sink");
                var last = ((Gst.Bin) rest).find_unlinked_pad (Gst.PadDirection.SRC);
                rest.add_pad (new Gst.GhostPad ("sink", first));
                rest.add_pad (new Gst.GhostPad ("src", last));
                if (!source.link (rest)) {
                    throw new IOError.FAILED ("The screen could not be captured");
                }
                bin.add_pad (new Gst.GhostPad ("src", rest.get_static_pad ("src")));
                video = bin;
            } else {
                video = Gst.parse_bin_from_description (
                    ("pipewiresrc path=%u do-timestamp=true keepalive-time=1000 ! "
                     + "video/x-raw,format=(string){BGRx,BGRA},width=%d,height=%d,max-framerate=%d/1 ! %s").printf (node, width, height, fps, send),
                    true);
            }
            add_source (video, video_line);
            video_encoder = ((Gst.Bin) video).get_by_name ("encoder");
            target_kbps = current_kbps = kbps;
            video_out = ((Gst.Bin) video).get_by_name ("pay").get_static_pad ("src");

            if (audio_line >= 0) {
                try {
                    var sound = Gst.parse_bin_from_description (
                        ("pipewiresrc do-timestamp=true %s ! audioconvert ! audioresample ! "
                         + "audio/x-raw,rate=48000,channels=2 ! queue ! "
                         + "opusenc bitrate=128000 frame-size=10 audio-type=restricted-lowdelay ! rtpopuspay pt=%d ! "
                         + "capsfilter caps=\"application/x-rtp,media=audio,encoding-name=OPUS,payload=%d,clock-rate=48000\"").printf (
                            /* What the speakers play, not what a microphone hears */
                            software_capture_sink ? "stream-properties=\"p,stream.capture.sink=true\"" : "",
                            audio_payload, audio_payload), true);
                    add_source (sound, audio_line);
                    audio = sound;
                } catch (Error e) {
                    warning ("No sound: %s", e.message);
                }
            }

            var bus = pipeline.get_bus ();
            watch = bus.add_watch (Priority.DEFAULT, on_message);
            pipeline.set_state (Gst.State.PLAYING);
            adapting = Timeout.add_seconds (2, () => {
                adapt ();
                return Source.CONTINUE;
            });

            var reply = new Gst.Promise ();
            Signal.emit_by_name (webrtc, "create-answer", null, reply);
            /* Nothing has to happen on this thread for it to be answered */
            if (reply.wait () != Gst.PromiseResult.REPLIED) {
                throw new IOError.FAILED ("Could not answer");
            }
            unowned var structure = reply.get_reply ();
            Gst.WebRTCSessionDescription? local = null;
            if (structure != null) {
                structure.get ("answer", typeof (Gst.WebRTCSessionDescription), out local, null);
            }
            if (local == null) {
                throw new IOError.FAILED ("Could not answer");
            }
            yield apply ("set-local-description", local);
            yield gathered ();

            Gst.WebRTCSessionDescription complete;
            webrtc.get ("local-description", out complete);
            return complete.sdp.as_text ();
        }

        private void add_source (Gst.Element source, int line) throws Error {
            pipeline.add (source);
            /* What the offer made of it is to receive: we are the side that sends */
            Gst.WebRTCRTPTransceiver? existing = null;
            Signal.emit_by_name (webrtc, "get-transceiver", line, out existing);
            if (existing != null) {
                existing.direction = Gst.WebRTCRTPTransceiverDirection.SENDONLY;
            }
            var sink = webrtc.request_pad_simple ("sink_%d".printf (line));
            if (sink == null || source.get_static_pad ("src").link (sink) != Gst.PadLinkReturn.OK) {
                throw new IOError.FAILED ("Could not connect the %s", line == 0 ? "picture" : "sound");
            }
        }

        private async void apply (string signal_name, Gst.WebRTCSessionDescription description) {
            var promise = new Gst.Promise ();
            Signal.emit_by_name (webrtc, signal_name, description, promise);
            promise.wait ();
            unowned var reply = promise.get_reply ();
            if (reply != null && reply.has_field ("error")) {
                warning ("%s: %s", signal_name, reply.to_string ());
            }
        }

        /* The viewer takes no later addresses, so they all go in the answer */
        private async void gathered () {
            for (var i = 0; i < 250; i++) {
                Gst.WebRTCICEGatheringState state;
                webrtc.get ("ice-gathering-state", out state);
                if (state == Gst.WebRTCICEGatheringState.COMPLETE) {
                    return;
                }
                Timeout.add (20, gathered.callback);
                yield;
            }
        }

        /* Sends less when the viewer reports packets going missing, and works back up once they stop */
        private void adapt () {
            var promise = new Gst.Promise ();
            Signal.emit_by_name (webrtc, "get-stats", (Gst.Pad?) null, promise);
            if (promise.wait () != Gst.PromiseResult.REPLIED) {
                return;
            }
            unowned var reply = promise.get_reply ();
            if (reply == null) {
                return;
            }
            double sent = 0, missing = 0;
            for (var i = 0; i < reply.n_fields (); i++) {
                unowned var value = reply.get_value (reply.nth_field_name (i));
                if (!value.holds (typeof (Gst.Structure))) {
                    continue;
                }
                unowned var stats = (Gst.Structure) value.get_boxed ();
                if (stats.has_field ("packets-lost") && stats.has_field ("round-trip-time")) {
                    missing += number (stats, "packets-lost");
                } else if (stats.has_field ("packets-sent")) {
                    sent += number (stats, "packets-sent");
                }
            }
            var new_sent = sent - packets_sent;
            var new_missing = missing - packets_lost;
            packets_sent = sent;
            packets_lost = missing;
            if (new_sent < 50) {
                return;
            }
            var share = new_missing / new_sent;
            var kbps = current_kbps;
            if (share > 0.03) {
                clean_rounds = 0;
                kbps = int.max ((int) (current_kbps * 0.75), int.min (2000, target_kbps));
            } else if (share < 0.005 && ++clean_rounds >= 3) {
                kbps = int.min ((int) (current_kbps * 1.15), target_kbps);
            }
            if (kbps != current_kbps) {
                current_kbps = kbps;
                video_encoder.set ("bitrate", encoder == "openh264enc" ? kbps * 1000 : kbps);
                debug ("%.1f%% lost: now %d kbit/s", share * 100, kbps);
            }
        }

        private static double number (Gst.Structure stats, string field) {
            var as_double = Value (typeof (double));
            unowned var value = stats.get_value (field);
            return value != null && value.transform (ref as_double) ? as_double.get_double () : 0;
        }

        /* A whole picture, for a viewer that has just arrived or lost one */
        public void send_keyframe () {
            if (video_out != null) {
                video_out.send_event (Gst.Video.event_new_upstream_force_key_unit (Gst.CLOCK_TIME_NONE, true, 0));
            }
        }

        public void send (uint8[] data) {
            foreach (var channel in channels) {
                if (channel.label == "input") {
                    channel.send_data (new Bytes (data));
                }
            }
        }

        public void send_word (string word) {
            foreach (var channel in channels) {
                if (channel.label == "input") {
                    channel.send_string (word);
                }
            }
        }

        public void stop () {
            if (stopped) {
                return;
            }
            stopped = true;
            if (watch != 0) {
                Source.remove (watch);
                watch = 0;
            }
            if (lost != 0) {
                Source.remove (lost);
                lost = 0;
            }
            if (adapting != 0) {
                Source.remove (adapting);
                adapting = 0;
            }
            channels = {};
            if (hdr_capture != null) {
                PortholeCapture.stop (hdr_capture);
                hdr_capture = null;
            }
            pipeline.set_state (Gst.State.NULL);
        }

        /* Called from GStreamer's threads; everything is handed to the main loop */
        private static void on_data_channel (Gst.Element webrtc, Gst.WebRTCDataChannel channel, Media self) {
            channel.on_message_data.connect (self.on_data);
            channel.on_message_string.connect (self.on_string);
            Idle.add (() => {
                self.channels += channel;
                return Source.REMOVE;
            });
        }

        private void on_state_changed () {
            Idle.add (check_connection);
        }

        private void on_data (Gst.WebRTCDataChannel channel, Bytes? data) {
            if (data != null) {
                var copy = data;
                Idle.add (() => {
                    input (copy);
                    return Source.REMOVE;
                });
            }
        }

        private void on_string (Gst.WebRTCDataChannel channel, string? text) {
            if (text != null) {
                var copy = text;
                Idle.add (() => {
                    message (copy);
                    return Source.REMOVE;
                });
            }
        }

        private bool check_connection () {
            if (stopped) {
                return Source.REMOVE;
            }
            Gst.WebRTCPeerConnectionState connection;
            Gst.WebRTCICEConnectionState ice;
            webrtc.get ("connection-state", out connection);
            webrtc.get ("ice-connection-state", out ice);
            var broken = connection == Gst.WebRTCPeerConnectionState.FAILED
                         || connection == Gst.WebRTCPeerConnectionState.CLOSED
                         || ice == Gst.WebRTCICEConnectionState.FAILED
                         || ice == Gst.WebRTCICEConnectionState.DISCONNECTED;
            if (broken && lost == 0) {
                lost = Timeout.add_seconds (LOST_SECONDS, () => {
                    lost = 0;
                    ended ("The viewer went away");
                    return Source.REMOVE;
                });
            } else if (!broken && lost != 0) {
                Source.remove (lost);
                lost = 0;
            }
            return Source.REMOVE;
        }

        private bool on_message (Gst.Bus bus, Gst.Message message) {
            if (message.type != Gst.MessageType.ERROR) {
                return Source.CONTINUE;
            }
            Error error;
            string detail;
            message.parse_error (out error, out detail);
            for (Gst.Object? at = message.src; at != null; at = at.get_parent ()) {
                if (at == audio) {
                    warning ("No sound: %s", error.message);
                    return Source.CONTINUE;
                }
            }
            warning ("%s: %s", error.message, detail);
            watch = 0;
            ended (error.message);
            return Source.REMOVE;
        }
    }
}
