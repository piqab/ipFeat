#include <jni.h>
#include <stdint.h>
#include <stdlib.h>

int ipfeat_init(JNIEnv *env, jclass klass);
jint ipfeat_strlen(JNIEnv *env, jstring text);
const jchar *ipfeat_chars(JNIEnv *env, jstring text);
void ipfeat_release_chars(JNIEnv *env, jstring text, const jchar *chars);
jstring ipfeat_string(JNIEnv *env, const jchar *chars, jint len);
jint ipfeat_array_length(JNIEnv *env, jbyteArray input);
void ipfeat_read_bytes(JNIEnv *env, jbyteArray input, jint size, void *output);
int ipfeat_protect(int64_t generation, int fd);
jchar *ipfeat_callback(int ask, int64_t generation, int transport, const char *first, const char *second, int every, jint *len);
