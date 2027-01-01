project('orbylis-porthole-host', 'vala', 'c', version: '27.0', license: 'GPL-3.0-or-later', meson_version: '>= 0.64')

prefix = get_option('prefix')
libexecdir = prefix / get_option('libexecdir')
datadir = prefix / get_option('datadir')
libdir = prefix / get_option('libdir')

glib = dependency('glib-2.0', version: '>= 2.80')
gio = [glib, dependency('gobject-2.0'), dependency('gio-2.0'), dependency('gio-unix-2.0')]
json = dependency('json-glib-1.0')
soup = dependency('libsoup-3.0')
add_project_arguments('-DGETTEXT_PACKAGE="orbylis-porthole-host"', language: 'c')

agent_sources = files(
    'src/agent/Main.vala', 'src/agent/Session.vala', 'src/agent/Media.vala', 'src/agent/Mutter.vala',
    'src/agent/Input.vala', 'vapi/porthole-capture.vapi',
)
# HDR capture, which GStreamer's PipeWire source does not do. A library of its own, so that PipeWire is not given to Vala.
capture = static_library('porthole-capture', 'src/agent/capture.c',
                         dependencies: [dependency('gstreamer-1.0'), dependency('libpipewire-0.3')])
capture_dep = declare_dependency(link_with: capture, include_directories: include_directories('src/agent'),
                                 dependencies: dependency('gstreamer-1.0'))
agent_deps = gio + [capture_dep, json, soup,
    dependency('gstreamer-1.0'), dependency('gstreamer-sdp-1.0'), dependency('gstreamer-webrtc-1.0'),
    dependency('gstreamer-video-1.0'), meson.get_compiler('c').find_library('m')]

executable(
    'orbylis-porthole-agent', agent_sources,
    dependencies: agent_deps,
    vala_args: ['--pkg', 'posix'],
    c_args: ['-DGST_USE_UNSTABLE_API'],
    install: true,
    install_dir: libexecdir,
)
# Never installed: it can be told to trust whoever calls and to do without the switch
agent_for_tests = executable(
    'orbylis-porthole-agent-test', agent_sources,
    dependencies: agent_deps,
    vala_args: ['--pkg', 'posix', '-D', 'PORTHOLE_TEST'],
    c_args: ['-DGST_USE_UNSTABLE_API'],
)

posix = meson.get_compiler('vala').find_library('posix')
executable(
    'orbylis-porthole-hostd',
    'src/hostd/Main.vala', 'src/hostd/Server.vala', 'src/hostd/Sessions.vala', 'src/hostd/Limits.vala',
    'src/hostd/pam.c', 'vapi/porthole-pam.vapi',
    dependencies: gio + [json, soup, posix, meson.get_compiler('c').find_library('pam')],
    include_directories: include_directories('src/hostd'),
    install: true,
    install_dir: libexecdir,
)

test('limits', executable('limits-test', 'tests/limits-test.vala', 'src/hostd/Limits.vala', dependencies: gio))

conf = configuration_data({ 'libexecdir': libexecdir })
unitdir = prefix / 'lib' / 'systemd'
foreach unit : ['orbylis-porthole-hostd.service', 'orbylis-porthole-session@.service']
    configure_file(input: 'data' / unit + '.in', output: unit, configuration: conf,
                   install_dir: unitdir / 'system')
endforeach
configure_file(input: 'data/orbylis-porthole-agent.service.in', output: 'orbylis-porthole-agent.service',
               configuration: conf, install_dir: unitdir / 'user')
install_data('data/orbylis-porthole-agent.socket', install_dir: unitdir / 'user')
install_data('data/orbylis-porthole-session', install_dir: libexecdir, install_mode: 'rwxr-xr-x')
install_data('data/orbylis-porthole.pam', rename: 'orbylis-porthole', install_dir: prefix / 'lib' / 'pam.d')
install_data('data/orbylis-porthole-session.pam', rename: 'orbylis-porthole-session',
             install_dir: prefix / 'lib' / 'pam.d')
install_data('data/orbylis-porthole.xml', install_dir: prefix / 'lib' / 'firewalld' / 'services')
install_data('data/porthole.conf', install_dir: datadir / 'orbylis-pairing' / 'services.d')
test('forward', executable('forward-test', 'tests/forward-test.vala', 'src/hostd/Sessions.vala',
                           dependencies: gio + [posix]), timeout: 30)
install_data('data/orbylis-porthole.rules', rename: '50-orbylis-porthole.rules',
             install_dir: datadir / 'polkit-1' / 'rules.d')

# hostd itself: the test copy has made-up people and PAM (tests/fake-system.c), so it needs no root. Never installed.
hostd_test = executable(
    'orbylis-porthole-hostd-test',
    'src/hostd/Main.vala', 'src/hostd/Server.vala', 'src/hostd/Sessions.vala', 'src/hostd/Limits.vala',
    'tests/fake-system.c', 'vapi/porthole-pam.vapi',
    dependencies: gio + [json, soup, posix],
    include_directories: include_directories('src/hostd'),
)
test('hostd', executable('hostd-test', 'tests/HostdTest.vala', 'tests/common.vala', dependencies: gio + [json, soup, posix]),
     args: [hostd_test], timeout: 120)

# The agent's test build with stand-ins for the desktop; `stream` adds a PipeWire and a viewer of the test's own
agent_test = executable(
    'agent-test', 'tests/AgentTest.vala', 'tests/StreamTest.vala', 'tests/common.vala',
    dependencies: gio + [json, soup, posix, dependency('gstreamer-1.0'), dependency('gstreamer-sdp-1.0'),
                         dependency('gstreamer-webrtc-1.0')],
    vala_args: ['--pkg', 'posix'],
    c_args: ['-DGST_USE_UNSTABLE_API'],
)
test('agent', agent_test, args: ['api', agent_for_tests], timeout: 60)
test('stream', agent_test, args: ['stream', agent_for_tests], timeout: 150)
