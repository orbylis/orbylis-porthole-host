/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* root's requests go to a socket only if the person it was asked for is the one listening there */
using PortholeHost;

static ThreadedSocketService listener;
static int requests = 0;

async void check (string path) {
    var sessions = new Sessions ();
    sessions.socket_override = path;
    Bytes reply;
    try {
        var status = yield sessions.forward ((uint) Posix.getuid (), "GET", "/api/displays", null, out reply);
        assert (status == 200);
        assert (reply.compare (new Bytes ("[]".data)) == 0);
    } catch (Error e) {
        error ("%s", e.message);
    }
    var before = requests;
    try {
        yield sessions.forward ((uint) Posix.getuid () + 1, "GET", "/api/displays", null, out reply);
        assert_not_reached ();
    } catch (Error e) {
        assert (e is IOError.PERMISSION_DENIED);
    }
    /* and nothing was said to them */
    assert (requests == before);
}

void test_owner () {
    try {
        var folder = DirUtils.make_tmp ("porthole-XXXXXX");
        var path = Path.build_filename (folder, "api.sock");
        listener = new ThreadedSocketService (2);
        SocketAddress effective;
        listener.add_address (new UnixSocketAddress (path), SocketType.STREAM, SocketProtocol.DEFAULT, null,
                              out effective);
        listener.run.connect ((connection) => {
            var buffer = new uint8[4096];
            try {
                if (connection.input_stream.read (buffer) > 0) {
                    requests++;
                    connection.output_stream.write_all (
                        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n[]".data, null);
                }
                connection.close ();
            } catch (Error e) {
                debug ("%s", e.message);
            }
            return true;
        });
        var loop = new MainLoop ();
        check.begin (path, () => loop.quit ());
        loop.run ();
        FileUtils.unlink (path);
        DirUtils.remove (folder);
    } catch (Error e) {
        error ("%s", e.message);
    }
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/forward/owner", test_owner);
    return Test.run ();
}
