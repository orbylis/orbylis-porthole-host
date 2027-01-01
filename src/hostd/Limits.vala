/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

/* Who may try a password, and who is signed in. No I/O: the clock is given. */
namespace PortholeHost {
    public class Limits : Object {
        public const int TRIES = 5;
        public const int64 WINDOW = 15 * 60;

        /* Failures by address and by account, as seconds */
        private HashTable<string, GenericArray<int64?>> failures =
            new HashTable<string, GenericArray<int64?>> (str_hash, str_equal);

        private int recent (string key, int64 now) {
            var times = failures[key];
            if (times == null) {
                return 0;
            }
            while (times.length > 0 && now - times[0] >= WINDOW) {
                times.remove_index (0);
            }
            if (times.length == 0) {
                failures.remove (key);
            }
            return times.length;
        }

        private void add (string key, int64 now) {
            var times = failures[key];
            if (times == null) {
                times = new GenericArray<int64?> ();
                failures[key] = times;
            }
            times.add (now);
        }

        /* Whether this address may try this account now */
        public bool may_try (string address, string user, int64 now) {
            return recent ("a " + address, now) < TRIES && recent ("u " + user, now) < TRIES;
        }

        /* Counted before the answer is known, so that asking many at once gains nothing */
        public void tried (string address, string user, int64 now) {
            add ("a " + address, now);
            add ("u " + user, now);
        }

        public void succeeded (string address, string user) {
            failures.remove ("a " + address);
            failures.remove ("u " + user);
        }
    }

    public class Token : Object {
        public const int64 IDLE = 12 * 60 * 60;

        public string user;
        public uint uid;
        public string address;
        public int64 used;
        /* Whatever must live as long as the sign-in does */
        public Object? held;
    }

    public class Tokens : Object {
        private const int MOST = 32;
        private HashTable<string, Token> tokens = new HashTable<string, Token> (str_hash, str_equal);

        /* `secret`: the random string the bearer will show */
        public void add (string secret, string user, uint uid, string address, Object? held, int64 now) {
            prune (now);
            if (tokens.length >= MOST) {
                tokens.remove_all ();
            }
            var token = new Token ();
            token.user = user;
            token.uid = uid;
            token.address = address;
            token.used = now;
            token.held = held;
            tokens[secret] = token;
        }

        /* Good only from the address it was given to */
        public Token? find (string secret, string address, int64 now) {
            var token = tokens[secret];
            if (token == null || token.address != address || now - token.used >= Token.IDLE) {
                return null;
            }
            token.used = now;
            return token;
        }

        public void prune (int64 now) {
            tokens.foreach_remove ((secret, token) => now - token.used >= Token.IDLE);
        }
    }
}
