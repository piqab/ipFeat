//go:build android

#include "bridge.h"
#include <string.h>

static JavaVM *vm;
static jclass callbacks;
static jmethodID protect_method, owner_method, ask_method;

int ipfeat_init(JNIEnv *env, jclass klass) {
    if (callbacks != NULL) return 1;
    if ((*env)->GetJavaVM(env, &vm) != JNI_OK) return 0;
    jclass global = (*env)->NewGlobalRef(env, klass);
    if (!global) return 0;
    protect_method = (*env)->GetStaticMethodID(env, global, "protectSocket", "(JI)Z");
    owner_method = (*env)->GetStaticMethodID(env, global, "findOwner", "(JILjava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
    ask_method = (*env)->GetStaticMethodID(env, global, "askRoute", "(JLjava/lang/String;Ljava/lang/String;Z)Ljava/lang/String;");
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (!protect_method || !owner_method || !ask_method) {
        (*env)->DeleteGlobalRef(env, global);
        return 0;
    }
    callbacks = global;
    return 1;
}

jint ipfeat_strlen(JNIEnv *env, jstring text) { return (*env)->GetStringLength(env, text); }
const jchar *ipfeat_chars(JNIEnv *env, jstring text) { return (*env)->GetStringChars(env, text, NULL); }
void ipfeat_release_chars(JNIEnv *env, jstring text, const jchar *chars) { (*env)->ReleaseStringChars(env, text, chars); }
jstring ipfeat_string(JNIEnv *env, const jchar *chars, jint len) {
    const jchar zero = 0;
    return (*env)->NewString(env, len == 0 ? &zero : chars, len);
}
jint ipfeat_array_length(JNIEnv *env, jbyteArray input) { return (*env)->GetArrayLength(env, input); }
void ipfeat_read_bytes(JNIEnv *env, jbyteArray input, jint size, void *output) {
    (*env)->GetByteArrayRegion(env, input, 0, size, output);
}

static JNIEnv *ipfeat_attach(int *detach) {
    JNIEnv *env;
    *detach = 0;
    if (!vm || !callbacks) return NULL;
    jint status = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
    if (status == JNI_OK) return env;
    if (status != JNI_EDETACHED || (*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK) return NULL;
    *detach = 1;
    return env;
}

int ipfeat_protect(int64_t generation, int fd) {
    int detach;
    JNIEnv *env = ipfeat_attach(&detach);
    if (!env) return 0;
    jboolean ok = (*env)->CallStaticBooleanMethod(env, callbacks, protect_method, (jlong)generation, (jint)fd);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); ok = JNI_FALSE; }
    if (detach) (*vm)->DetachCurrentThread(vm);
    return ok == JNI_TRUE;
}

jchar *ipfeat_callback(int ask, int64_t generation, int transport, const char *first, const char *second, int every, jint *len) {
    int detach;
    jchar *copy = NULL;
    *len = 0;
    JNIEnv *env = ipfeat_attach(&detach);
    if (!env) return NULL;
    if ((*env)->PushLocalFrame(env, 4) < 0) goto done;
    jstring a = (*env)->NewStringUTF(env, first);
    jstring b = (*env)->NewStringUTF(env, second);
    if (!a || !b) goto frame;
    jstring result = ask
        ? (*env)->CallStaticObjectMethod(env, callbacks, ask_method, (jlong)generation, a, b, (jboolean)every)
        : (*env)->CallStaticObjectMethod(env, callbacks, owner_method, (jlong)generation, (jint)transport, a, b);
    if (!(*env)->ExceptionCheck(env) && result) {
        const jchar *chars = (*env)->GetStringChars(env, result, NULL);
        if (chars) {
            jint size = (*env)->GetStringLength(env, result);
            if (size > 0 && size < 4096 && (copy = malloc(size * sizeof(jchar)))) {
                memcpy(copy, chars, size * sizeof(jchar));
                *len = size;
            }
            (*env)->ReleaseStringChars(env, result, chars);
        }
    }
frame:
    (*env)->PopLocalFrame(env, NULL);
done:
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (detach) (*vm)->DetachCurrentThread(vm);
    return copy;
}
