/* Use the installed headers for ICU's versioned symbols and OpenSSL's EVP
 * interface. All buffers belong to the calling VM. */
#include <unicode/ustring.h>
#include <openssl/evp.h>
#include <time.h>
#include <stdio.h>
#include <stdint.h>
#include <errno.h>

FILE *lualike_standard_stream(int fd) {
    switch (fd) {
        case 0: return stdin;
        case 1: return stdout;
        case 2: return stderr;
        default: return NULL;
    }
}

int lualike_errno(void) { return errno; }

int lualike_setvbuf(FILE *stream, int mode, size_t size, int default_size) {
    const int modes[] = { _IONBF, _IOFBF, _IOLBF };
    return setvbuf(stream, NULL, modes[mode], default_size ? BUFSIZ : size);
}

int lualike_file_seek(FILE *stream, int origin, int64_t offset, int64_t *position) {
    const int whence[] = { SEEK_SET, SEEK_CUR, SEEK_END };
#ifdef _WIN32
    if (_fseeki64(stream, offset, whence[origin]) != 0) return errno;
    *position = _ftelli64(stream);
#else
    if ((int64_t)(off_t)offset != offset) return EOVERFLOW;
    if (fseeko(stream, (off_t)offset, whence[origin]) != 0) return errno;
    *position = ftello(stream);
#endif
    return *position < 0 ? errno : 0;
}

int lualike_case_map(int upper, UChar *out, int cap, const UChar *in, int len) {
    UErrorCode status = U_ZERO_ERROR;
    int count = upper ? u_strToUpper(out, cap, in, len, "", &status)
                      : u_strToLower(out, cap, in, len, "", &status);
    return U_SUCCESS(status) || status == U_BUFFER_OVERFLOW_ERROR ? count : -1;
}

int lualike_aes_cbc(int encrypt, const unsigned char *key, int key_len,
                    const unsigned char *iv, const unsigned char *input,
                    int len, unsigned char *output) {
    const EVP_CIPHER *cipher = key_len == 16 ? EVP_aes_128_cbc() :
                               key_len == 24 ? EVP_aes_192_cbc() : EVP_aes_256_cbc();
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) return -1;
    int n = 0, final = 0;
    int ok = EVP_CipherInit_ex(ctx, cipher, NULL, key, iv, encrypt) &&
             EVP_CipherUpdate(ctx, output, &n, input, len) &&
             EVP_CipherFinal_ex(ctx, output + n, &final);
    EVP_CIPHER_CTX_free(ctx);
    return ok ? n + final : -1;
}

/* mktime may write platform-specific fields beyond the nine POSIX ints. */
struct lua_tm {
    int sec, min, hour, mday, mon, year, wday, yday, isdst;
};

time_t lualike_mktime(struct lua_tm *fields) {
    struct tm tm = {
        .tm_sec = fields->sec, .tm_min = fields->min, .tm_hour = fields->hour,
        .tm_mday = fields->mday, .tm_mon = fields->mon, .tm_year = fields->year,
        .tm_isdst = fields->isdst
    };
    time_t result = mktime(&tm);
    *fields = (struct lua_tm){
        tm.tm_sec, tm.tm_min, tm.tm_hour, tm.tm_mday, tm.tm_mon, tm.tm_year,
        tm.tm_wday, tm.tm_yday, tm.tm_isdst
    };
    return result;
}
