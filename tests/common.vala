/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* What the tests that run the programs have in common */

delegate bool Condition ();

void wait_for (owned Condition condition, string what, int seconds = 30) {
    var end = get_monotonic_time () + seconds * 1000000;
    while (!condition ()) {
        if (get_monotonic_time () > end) {
            error ("Timed out waiting for %s", what);
        }
        MainContext.default ().iteration (false);
        Thread.usleep (2000);
    }
}

void settle (int milliseconds = 300) {
    var end = get_monotonic_time () + milliseconds * 1000;
    wait_for (() => get_monotonic_time () > end, "a moment");
}

class Answer {
    public uint status;
    public string body = "";
    public Soup.MessageHeaders headers;

    public Json.Object json () {
        var parser = new Json.Parser ();
        try {
            parser.load_from_data (body);
        } catch (Error e) {
            error ("Not JSON: %s", body);
        }
        /* The parser goes: the object is kept by the reference returned */
        return parser.get_root ().get_object ();
    }
}

/* One request, with the main loop running meanwhile, as the fakes answer from it */
Answer request (Soup.Session http, string method, string url, string? body = null,
                HashTable<string, string>? headers = null) {
    var message = new Soup.Message (method, url);
    if (body != null) {
        message.set_request_body_from_bytes ("application/json", new Bytes (body.data));
    }
    if (headers != null) {
        headers.foreach ((name, value) => message.request_headers.replace (name, value));
    }
    /* The program under test made its own certificate */
    message.accept_certificate.connect (() => true);
    Answer? answer = null;
    http.send_and_read_async.begin (message, Priority.DEFAULT, null, (object, result) => {
        try {
            var bytes = http.send_and_read_async.end (result);
            var text = new StringBuilder ();
            text.append_len ((string) bytes.get_data (), (ssize_t) bytes.get_size ());
            answer = new Answer ();
            answer.status = message.status_code;
            answer.body = text.str;
            answer.headers = message.response_headers;
        } catch (Error e) {
            error ("%s %s: %s", method, url, e.message);
        }
    });
    wait_for (() => answer != null, method + " " + url, 60);
    return answer;
}

/* Runs to its end, with the main loop going; its exit status */
int finish (Subprocess process) {
    var done = false;
    process.wait_async.begin (null, () => done = true);
    wait_for (() => done, "a program to end");
    return process.get_if_exited () ? process.get_exit_status () : -1;
}
