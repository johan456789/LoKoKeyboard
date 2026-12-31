--[[--
The reader's TLS identity and the few crypto primitives pairing needs, through
LuaJIT FFI to the libcrypto (LibreSSL) that KOReader bundles.

Opaque pointers are declared as void* so these declarations never clash with
other cdefs of the same structs.
]]
local ffi = require("ffi")

ffi.cdef[[
void *EC_KEY_new_by_curve_name(int nid);
void EC_KEY_set_asn1_flag(void *key, int flag);
int EC_KEY_generate_key(void *key);
void EC_KEY_free(void *key);
void *EVP_PKEY_new(void);
int EVP_PKEY_set1_EC_KEY(void *pkey, void *key);
void EVP_PKEY_free(void *pkey);
void *X509_new(void);
void X509_free(void *x);
int X509_set_version(void *x, long version);
void *X509_get_serialNumber(void *x);
int ASN1_INTEGER_set(void *a, long v);
void *X509_getm_notBefore(const void *x);
void *X509_getm_notAfter(const void *x);
void *X509_gmtime_adj(void *s, long adj);
int X509_set_pubkey(void *x, void *pkey);
void *X509_get_subject_name(const void *x);
int X509_set_issuer_name(void *x, void *name);
int X509_NAME_add_entry_by_txt(void *name, const char *field, int type, const unsigned char *bytes, int len, int loc, int set);
const void *EVP_sha256(void);
const void *EVP_sha384(void);
int X509_sign(void *x, void *pkey, const void *md);
const void *BIO_s_mem(void);
void *BIO_new(const void *type);
int BIO_free(void *a);
long BIO_ctrl(void *bp, int cmd, long larg, void *parg);
int PEM_write_bio_PrivateKey(void *bp, void *x, const void *enc, unsigned char *kstr, int klen, void *cb, void *u);
int PEM_write_bio_X509(void *bp, void *x);
int CRYPTO_memcmp(const void *a, const void *b, size_t len);
int RAND_bytes(unsigned char *buf, int num);
unsigned char *HMAC(const void *evp_md, const void *key, int key_len, const unsigned char *d, size_t n, unsigned char *md, unsigned int *md_len);
unsigned char *SHA256(const unsigned char *d, size_t n, unsigned char *md);
]]

local libcrypto = ffi.loadlib and ffi.loadlib("crypto", "57") or ffi.load("crypto")

local NID_secp384r1 = 715
local OPENSSL_EC_NAMED_CURVE = 1
local MBSTRING_ASC = 0x1001
local BIO_CTRL_INFO = 3

local M = {}

--- Returns n cryptographically random bytes.
function M.random(n)
    local buf = ffi.new("unsigned char[?]", n)
    assert(libcrypto.RAND_bytes(buf, n) == 1, "RAND_bytes failed")
    return ffi.string(buf, n)
end

function M.hmac_sha256(key, data)
    local out = ffi.new("unsigned char[32]")
    local len = ffi.new("unsigned int[1]")
    assert(libcrypto.HMAC(libcrypto.EVP_sha256(), key, #key, data, #data, out, len) ~= nil, "HMAC failed")
    return ffi.string(out, len[0])
end

function M.sha256(data)
    local out = ffi.new("unsigned char[32]")
    libcrypto.SHA256(data, #data, out)
    return ffi.string(out, 32)
end

local function bio_string(bio)
    local ptr = ffi.new("char*[1]")
    local len = libcrypto.BIO_ctrl(bio, BIO_CTRL_INFO, 0, ptr)
    return ffi.string(ptr[0], len)
end

--- Generates an ECDSA P-384 key and a self-signed certificate signed with
--- SHA-384. Returns key_pem, cert_pem.
function M.generate(common_name)
    local ec = ffi.gc(libcrypto.EC_KEY_new_by_curve_name(NID_secp384r1), libcrypto.EC_KEY_free)
    assert(ec ~= nil, "EC_KEY_new_by_curve_name failed")
    libcrypto.EC_KEY_set_asn1_flag(ec, OPENSSL_EC_NAMED_CURVE)
    assert(libcrypto.EC_KEY_generate_key(ec) == 1, "EC_KEY_generate_key failed")
    local pkey = ffi.gc(libcrypto.EVP_PKEY_new(), libcrypto.EVP_PKEY_free)
    assert(libcrypto.EVP_PKEY_set1_EC_KEY(pkey, ec) == 1, "EVP_PKEY_set1_EC_KEY failed")

    local x = ffi.gc(libcrypto.X509_new(), libcrypto.X509_free)
    assert(libcrypto.X509_set_version(x, 2) == 1)
    local serial = M.random(4)
    local n = 0
    for i = 1, 4 do n = n * 256 + serial:byte(i) end
    assert(libcrypto.ASN1_INTEGER_set(libcrypto.X509_get_serialNumber(x), n % 0x7fffffff + 1) == 1)
    assert(libcrypto.X509_gmtime_adj(libcrypto.X509_getm_notBefore(x), -86400) ~= nil)
    assert(libcrypto.X509_gmtime_adj(libcrypto.X509_getm_notAfter(x), 20 * 365 * 86400) ~= nil)
    assert(libcrypto.X509_set_pubkey(x, pkey) == 1)
    local name = libcrypto.X509_get_subject_name(x)
    assert(libcrypto.X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, common_name, -1, -1, 0) == 1)
    assert(libcrypto.X509_set_issuer_name(x, name) == 1)
    assert(libcrypto.X509_sign(x, pkey, libcrypto.EVP_sha384()) > 0, "X509_sign failed")

    local kb = ffi.gc(libcrypto.BIO_new(libcrypto.BIO_s_mem()), libcrypto.BIO_free)
    assert(libcrypto.PEM_write_bio_PrivateKey(kb, pkey, nil, nil, 0, nil, nil) == 1)
    local cb = ffi.gc(libcrypto.BIO_new(libcrypto.BIO_s_mem()), libcrypto.BIO_free)
    assert(libcrypto.PEM_write_bio_X509(cb, x) == 1)
    return bio_string(kb), bio_string(cb)
end

--- Constant-time comparison of two strings.
function M.equal(a, b)
    if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then
        return false
    end
    return libcrypto.CRYPTO_memcmp(a, b, #a) == 0
end

local function b64url_encode(s)
    local mime = require("mime")
    return (mime.b64(s):gsub("+", "-"):gsub("/", "_"):gsub("=", ""))
end

local function b64url_decode(s)
    if type(s) ~= "string" or s:find("[^%w%-_]") then return nil end
    local mime = require("mime")
    s = s:gsub("-", "+"):gsub("_", "/")
    s = s .. string.rep("=", (4 - #s % 4) % 4)
    return (mime.unb64(s))
end

M.b64url_encode = b64url_encode
M.b64url_decode = b64url_decode

function M.hex_to_bin(hex)
    return (hex:gsub("%x%x", function(c) return string.char(tonumber(c, 16)) end))
end

--- 6-digit matching number binding the token, the phone's fresh nonce and both
--- certificates. All inputs are raw bytes; the nonce never appears in the QR.
function M.pairing_code(token, nonce, reader_fp, phone_fp)
    local mac = M.hmac_sha256(token, "lokokb-pair-v1" .. nonce .. reader_fp .. phone_fp)
    local n = ((mac:byte(1) * 256 + mac:byte(2)) * 256 + mac:byte(3)) * 256 + mac:byte(4)
    return string.format("%06d", n % 1000000)
end

return M
