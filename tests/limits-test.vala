/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * SPDX-FileCopyrightText: 2026 Orbylis Desktop
 */

using PortholeHost;

void test_lockout () {
    var limits = new Limits ();
    for (var i = 0; i < Limits.TRIES; i++) {
        assert (limits.may_try ("100.64.0.1", "ada", i));
        limits.tried ("100.64.0.1", "ada", i);
    }
    /* The address is out, whoever it asks for; and the account, wherever it is asked from */
    assert (!limits.may_try ("100.64.0.1", "ada", 10));
    assert (!limits.may_try ("100.64.0.1", "grace", 10));
    assert (!limits.may_try ("100.64.0.2", "ada", 10));
    assert (limits.may_try ("100.64.0.2", "grace", 10));
    assert (limits.may_try ("100.64.0.1", "ada", Limits.WINDOW + Limits.TRIES));
}

void test_success_forgets () {
    var limits = new Limits ();
    for (var i = 0; i < Limits.TRIES - 1; i++) {
        limits.tried ("a", "ada", i);
    }
    limits.succeeded ("a", "ada");
    for (var i = 0; i < Limits.TRIES - 1; i++) {
        limits.tried ("a", "ada", 100 + i);
    }
    assert (limits.may_try ("a", "ada", 200));
}

void test_tokens () {
    var tokens = new Tokens ();
    tokens.add ("secret", "ada", 1000, "100.64.0.1", null, 0);
    assert (tokens.find ("secret", "100.64.0.1", 10).user == "ada");
    assert (tokens.find ("secret", "100.64.0.2", 10) == null);
    assert (tokens.find ("other", "100.64.0.1", 10) == null);
    /* Used, it lasts; left alone, it ends */
    assert (tokens.find ("secret", "100.64.0.1", Token.IDLE) != null);
    assert (tokens.find ("secret", "100.64.0.1", 2 * Token.IDLE) == null);
}

int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/limits/lockout", test_lockout);
    Test.add_func ("/limits/success", test_success_forgets);
    Test.add_func ("/limits/tokens", test_tokens);
    return Test.run ();
}
