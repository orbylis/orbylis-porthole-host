[CCode (cheader_filename = "pam.h")]
namespace Porthole {
    [Compact]
    [CCode (cname = "PortholeLogin", free_function = "porthole_login_free")]
    public class Login {
        [CCode (cname = "porthole_login_new")]
        public static Login? open (string service, string user, string password, string from, out string? problem);
    }
}
