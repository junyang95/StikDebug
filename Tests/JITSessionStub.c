#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "idevice.h"

// Every resource has a single owner. Check cleanup order even for handles
// populated on an FFI failure, and reject calls made after a null result.
static char fault[64];
static int commands, proxy_attempts;
static void *server, *proxy, *command, *reply, *info, *list;
static IdeviceFfiError *error;
static int fails(const char *name) { return strcmp(fault, name) == 0; }
void session_test_begin(const char *name) {
    snprintf(fault, sizeof(fault), "%s", name);
    commands = proxy_attempts = 0;
}
void session_test_end(int expected_commands, int expected_proxies) {
    assert(!server && !proxy && !command && !reply && !info && !list && !error);
    assert(commands == expected_commands && proxy_attempts == expected_proxies);
}
IdeviceFfiError *session_test_error(const char *message) {
    assert(!error);
    error = calloc(1, sizeof(*error));
    error->code = 1; error->sub_code = 7; error->message = message;
    return error;
}
void idevice_error_free(IdeviceFfiError *e) { assert(e && e == error); free(e); error = NULL; }

IdeviceFfiError *remote_server_connect_rsd(AdapterHandle *a, RsdHandshakeHandle *h, RemoteServerHandle **out) {
    if (fails("missing server")) return NULL;
    *out = server = (void *)1;
    return fails("partial server") ? session_test_error("reset") : NULL;
}
void remote_server_free(RemoteServerHandle *p) { assert(p && p == server && !proxy && !info); server = NULL; }
IdeviceFfiError *debug_proxy_connect_rsd(AdapterHandle *a, RsdHandshakeHandle *h, DebugProxyHandle **out) {
    assert(server);
    proxy_attempts++;
    if (fails("missing proxy")) return NULL;
    *out = proxy = (void *)2;
    return fails("partial proxy") ? session_test_error("reset") : NULL;
}
void debug_proxy_free(DebugProxyHandle *p) { assert(p && p == proxy && !command); proxy = NULL; }
IdeviceFfiError *debug_proxy_send_ack(DebugProxyHandle *p) {
    assert(p && p == proxy);
    return fails("ack") ? session_test_error("reset") : NULL;
}
void debug_proxy_set_ack_mode(DebugProxyHandle *p, int enabled) { assert(p == proxy && !enabled && commands == 1); }
DebugserverCommandHandle *debugserver_command_new(const char *name, const char *const *args, uintptr_t count) {
    assert(proxy && !command);
    if (fails("missing command")) return NULL;
    return command = strdup(name);
}
void debugserver_command_free(DebugserverCommandHandle *p) { assert(p && p == command && !reply); free(command); command = NULL; }
IdeviceFfiError *debug_proxy_send_command(DebugProxyHandle *p, DebugserverCommandHandle *c, char **out) {
    assert(p && p == proxy && c && c == command);
    commands++;
    *out = reply = strdup(fails("bad encoding") ? "\xff" : !strncmp(command, "vAttach;", 8) ? "T05" : "OK");
    return (fails("command error") || (fails("unsupported negotiation") && commands == 1))
        ? session_test_error("reset") : NULL;
}
void idevice_string_free(char *s) { assert(s && s == reply); free(reply); reply = NULL; }

IdeviceFfiError *device_info_new(RemoteServerHandle *p, DeviceInfoHandle **out) {
    assert(p && p == server);
    *out = info = (void *)3;
    return NULL;
}
void device_info_free(DeviceInfoHandle *p) { assert(p && p == info && !list); info = NULL; }
IdeviceFfiError *device_info_running_processes(DeviceInfoHandle *p, IdeviceRunningProcess ***out, uintptr_t *count) {
    assert(p && p == info);
    static IdeviceRunningProcess item = {.pid = 42, .name = "Fallback", .real_app_name = "\xff"};
    static IdeviceRunningProcess *items[] = {&item};
    *out = list = items; *count = 1;
    return NULL;
}
void device_info_running_processes_free(IdeviceRunningProcess **p, uintptr_t count) {
    assert(p && p == list && count == 1);
    list = NULL;
}
