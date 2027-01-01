[CCode (cheader_filename = "capture.h")]
namespace PortholeCapture {
    [CCode (cname = "porthole_capture_new")]
    public Gst.Element? create (uint node, int width, int height, int fps);
    [CCode (cname = "porthole_capture_stop")]
    public void stop (Gst.Element source);
}
