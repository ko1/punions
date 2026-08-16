/* WebSocket frame masking, the one hot loop of a WebSocket read path.
 *
 * Lives here rather than in either server because both use it: punicorn (one
 * Ractor per connection) and pumany (one thread per connection) share the
 * WebSocket/Cable layer, and this is its only native part. It is built into
 * build/<abi>/ next to puma_http11.so, so the $LOAD_PATH entry both servers
 * already add for Puma finds it too.
 *
 * Every client->server byte passes through here (RFC 6455 requires client
 * frames to be masked), and measurement put pure-Ruby unmasking at 61% of the
 * whole per-message server path -- more than both JSON parses combined. Ruby
 * has no bulk byte-XOR, so the best pure version boxes an Integer per 4 bytes
 * and tops out near 40 MB/s.
 *
 * The extension declares itself Ractor-safe: connections unmask inside their
 * own Ractor, and this function touches no global state.
 */
#include <ruby.h>
#include <ruby/encoding.h>
#include <string.h>

static VALUE
ws_mask_unmask(VALUE self, VALUE payload, VALUE key)
{
    StringValue(payload);
    StringValue(key);

    if (RSTRING_LEN(key) < 4) {
        rb_raise(rb_eArgError, "mask key must be 4 bytes");
    }

    const long len = RSTRING_LEN(payload);
    const unsigned char *const restrict src = (const unsigned char *)RSTRING_PTR(payload);
    const unsigned char *const restrict k = (const unsigned char *)RSTRING_PTR(key);

    VALUE out = rb_str_buf_new(len);
    rb_str_set_len(out, len);
    unsigned char *const restrict dst = (unsigned char *)RSTRING_PTR(out);

    /* Eight bytes at a time: the 4-byte key repeated into a 64-bit word. memcpy
     * rather than a cast keeps this defined on strict-alignment targets, and
     * every compiler turns it into a plain load. */
    uint64_t kw;
    unsigned char kbuf[8];
    memcpy(kbuf, k, 4);
    memcpy(kbuf + 4, k, 4);
    memcpy(&kw, kbuf, 8);

    long i = 0;
    for (; i + 8 <= len; i += 8) {
        uint64_t w;
        memcpy(&w, src + i, 8);
        w ^= kw;
        memcpy(dst + i, &w, 8);
    }
    for (; i < len; i++) {
        dst[i] = src[i] ^ k[i & 3];
    }

    rb_enc_associate(out, rb_ascii8bit_encoding());
    return out;
}

void
Init_ws_mask(void)
{
    /* Nothing here touches global state: the function reads two Strings and
     * returns a new one, so connection Ractors may call it directly. The
     * ecosystem's equivalent (websocket-driver's websocket_mask.c) omits this
     * declaration, which is why it raises Ractor::UnsafeError. */
    rb_ext_ractor_safe(true);

    VALUE mWSMask = rb_define_module("WSMask");
    rb_define_singleton_method(mWSMask, "unmask", ws_mask_unmask, 2);
}
