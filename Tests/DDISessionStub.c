#include "idevice.h"
#include <assert.h>

// 0 is a successful empty response, -1 means installed and -2 returns
// a partial installed result with an error. Positive values are FFI codes.
static int32_t cryptex, copy, connect_error, mount_error;
static int32_t cryptex_calls, copy_calls, mount_calls, allocations;

void ddi_setup(int32_t query, int32_t devices, int32_t connection, int32_t mount) {
    assert(allocations == 0);
    cryptex = query;
    copy = devices;
    connect_error = connection;
    mount_error = mount;
    cryptex_calls = copy_calls = mount_calls = 0;
}

int32_t ddi_cryptex_queries(void) { return cryptex_calls; }
int32_t ddi_device_queries(void) { return copy_calls; }
int32_t ddi_mount_attempts(void) { return mount_calls; }
int32_t ddi_outstanding(void) { return allocations; }

static void *allocate(size_t size) { allocations++; return calloc(1, size); }
static void release(void *ptr) { if (ptr) { allocations--; free(ptr); } }
static IdeviceFfiError *result(int32_t code) {
    if (!code) return NULL;
    IdeviceFfiError *error = allocate(sizeof(*error));
    error->code = code;
    switch (code) {
        case 1: error->message = "Socket(Os { code: 54, kind: ConnectionReset, message: \"Connection reset by peer\" })"; break;
        case 2: error->message = "Socket(Custom { kind: UnexpectedEof })"; break;
        case 3: error->message = "DeviceLocked"; break;
        default: error->message = "Other failure";
    }
    return error;
}
void idevice_error_free(IdeviceFfiError *error) { release(error); }
void idevice_data_free(uint8_t *data, uintptr_t len) { release(data); }
void plist_free(plist_t plist) { release(plist); }
void plist_get_uint_val(plist_t plist, uint64_t *value) { *value = 42; }
IdeviceFfiError *cryptexd_installed_ddi(AdapterHandle *adapter, RsdHandshakeHandle *handshake, InstalledCryptexC **out) {
    cryptex_calls++;
    if (cryptex < 0) *out = allocate(sizeof(**out));
    return result(cryptex == -1 ? 0 : cryptex == -2 ? 22 : cryptex);
}
void cryptexd_free_installed_cryptex(InstalledCryptexC *installed) { release(installed); }
IdeviceFfiError *cryptex1_assets_load(const char *path, Cryptex1AssetsHandle **assets) {
    *assets = allocate(1);
    return NULL;
}
void cryptex1_assets_free(Cryptex1AssetsHandle *assets) { release(assets); }
IdeviceFfiError *cryptexd_install_ddi(AdapterHandle *adapter, RsdHandshakeHandle *handshake,
                                    Cryptex1AssetsHandle *assets, InstalledCryptexC **installed) {
    mount_calls++;
    return result(mount_error);
}
IdeviceFfiError *image_mounter_connect_rsd(AdapterHandle *adapter, RsdHandshakeHandle *handshake,
                                          ImageMounterHandle **client) {
    *client = allocate(1);
    return result(connect_error);
}
void image_mounter_free(ImageMounterHandle *client) { release(client); }
IdeviceFfiError *image_mounter_copy_devices(ImageMounterHandle *client, plist_t **out, size_t *len) {
    copy_calls++;
    if (copy < 0) {
        *len = 1;
        *out = allocate(sizeof(plist_t));
        **out = allocate(1);
    }
    return result(copy == -1 ? 0 : copy == -2 ? 23 : copy);
}
IdeviceFfiError *lockdownd_connect_rsd(AdapterHandle *adapter, RsdHandshakeHandle *handshake,
                                      LockdowndClientHandle **client) {
    *client = allocate(1);
    return NULL;
}
void lockdownd_client_free(LockdowndClientHandle *client) { release(client); }
IdeviceFfiError *lockdownd_get_value(LockdowndClientHandle *client, const char *key,
                                    const char *domain, plist_t *out) {
    *out = allocate(1);
    return NULL;
}
IdeviceFfiError *image_mounter_mount_personalized_with_callback_rsd(
    ImageMounterHandle *client, AdapterHandle *adapter, RsdHandshakeHandle *handshake,
    const uint8_t *image, size_t image_len, const uint8_t *trust, size_t trust_len,
    const uint8_t *manifest, size_t manifest_len, const void *info, uint64_t chip,
    void (*callback)(size_t, size_t, void *), void *context) {
    mount_calls++;
    callback(1, 2, context);
    return result(mount_error);
}
