// Link against a macOS build of the same patched idevice sources. This uses
// only loopback and a transient in-memory pairing record, never a real device.
#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "idevice.h"

typedef struct {
    pthread_t owner;
    int count;
} PairingTraceProbe;

static void checkpoint(const char *name, void *context) {
    PairingTraceProbe *trace = context;
    assert(trace && pthread_equal(trace->owner, pthread_self()));
    assert(trace->count < 2);
    assert(strcmp(name, trace->count == 0 ? "rp.tcp" : "rp.verify") == 0);
    trace->count++;
}

static void *reset_after_first_byte(void *context) {
    int client = accept(*(int *)context, NULL, NULL);
    assert(client >= 0);
    char byte;
    assert(read(client, &byte, 1) == 1);
    struct linger reset = {1, 0};
    assert(setsockopt(client, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset)) == 0);
    close(client);
    return NULL;
}

int main(void) {
    alarm(20);
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in addr = {.sin_len = sizeof(addr), .sin_family = AF_INET,
                               .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof(addr);
    assert(listener >= 0 && bind(listener, (struct sockaddr *)&addr, len) == 0);
    assert(getsockname(listener, (struct sockaddr *)&addr, &len) == 0);
    RpPairingFileHandle *pairing = NULL;
    assert(!rp_pairing_file_generate("JITTest", &pairing) && pairing);
    AdapterHandle *adapter = NULL;
    RsdHandshakeHandle *handshake = NULL;
    PairingTraceProbe trace = {pthread_self(), 0};
    IdeviceFfiError *err = tunnel_create_rppairing_with_stages((struct sockaddr *)&addr, len,
        "JITTest", pairing, NULL, NULL, &adapter, &handshake, checkpoint, &trace);
    assert(err && trace.count == 1 && !adapter && !handshake);
    printf("PASS native refused endpoint stopped at rp.tcp (%d/%d)\n", err->code, err->sub_code);
    idevice_error_free(err);

    assert(listen(listener, 1) == 0);
    pthread_t peer;
    assert(pthread_create(&peer, NULL, reset_after_first_byte, &listener) == 0);
    trace.count = 0;
    err = tunnel_create_rppairing_with_stages((struct sockaddr *)&addr, len,
        "JITTest", pairing, NULL, NULL, &adapter, &handshake, checkpoint, &trace);
    assert(pthread_join(peer, NULL) == 0);
    assert(err && trace.count == 2 && !adapter && !handshake);
    assert(err->code == 1 && err->sub_code == 0 && err->message && strstr(err->message, "code: 54,"));
    printf("PASS native reset stopped at rp.verify (Socket 54, %d/%d)\n", err->code, err->sub_code);
    idevice_error_free(err);
    rp_pairing_file_free(pairing);
    close(listener);
    return 0;
}
