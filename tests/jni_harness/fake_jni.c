// A fake JavaVM/JNIEnv for host tests of android_gamepad_jni.c (#29). It
// implements only the calls the glue makes, can fail each setup step on
// demand, and counts live global refs so a retried setup can be checked for
// leaks. Single-threaded: one fake env for the test thread.
#include <jni.h>
#include <android/native_activity.h>
#include <string.h>

// ── Controls and observations, read and set by tests/jni_harness_test.zig ──
int fake_fail_attach = 0;           // AttachCurrentThread fails
int fake_fail_input_device = 0;     // FindClass("android/view/InputDevice") throws
int fake_fail_system_service = 0;   // getSystemService("input") returns null
int fake_shim_present = 0;          // the in-APK listener class loads
int fake_live_global_refs = 0;      // NewGlobalRef minus DeleteGlobalRef
int fake_registrations = 0;         // registerInputDeviceListener calls
int fake_unregistrations = 0;
int fake_devices_added = 0;         // labelle_gamepad_android_device_added calls

// Opaque handles: distinct addresses, never dereferenced by the glue.
static char h_activity, h_ctx_cls, h_im, h_im_cls, h_input_device_cls, h_string,
    h_listener_cls, h_listener, h_handler, h_handler_cls, h_looper, h_looper_cls,
    h_loader, h_loader_cls, h_ids, h_device;

static int pending_exception = 0;
static int attached = 0;
static jint device_ids[1] = {7};

static const char *const method_names[] = {
    "getSystemService", "getInputDeviceIds", "getDevice", "getName", "getDescriptor",
    "getSources", "getMainLooper", "<init>", "getClassLoader", "loadClass",
    "registerInputDeviceListener", "unregisterInputDeviceListener",
};

static jmethodID method(const char *name) {
    for (size_t i = 0; i < sizeof method_names / sizeof method_names[0]; i++) {
        if (strcmp(method_names[i], name) == 0) return (jmethodID)&method_names[i];
    }
    pending_exception = 1; // NoSuchMethodError
    return NULL;
}

static int is(jmethodID mid, const char *name) {
    return mid != NULL && strcmp(*(const char *const *)mid, name) == 0;
}

static jclass JNICALL find_class(JNIEnv *env, const char *name) {
    (void)env;
    if (strcmp(name, "android/view/InputDevice") == 0) {
        if (fake_fail_input_device) {
            pending_exception = 1;
            return NULL;
        }
        return (jclass)&h_input_device_cls;
    }
    if (strcmp(name, "android/os/Looper") == 0) return (jclass)&h_looper_cls;
    if (strcmp(name, "android/os/Handler") == 0) return (jclass)&h_handler_cls;
    if (strcmp(name, "java/lang/ClassLoader") == 0) return (jclass)&h_loader_cls;
    if (strcmp(name, "com/labelle/gamepad/LabelleInputDeviceListener") == 0 && fake_shim_present)
        return (jclass)&h_listener_cls;
    pending_exception = 1; // NoClassDefFoundError
    return NULL;
}

static jclass JNICALL get_object_class(JNIEnv *env, jobject obj) {
    (void)env;
    if (obj == (jobject)&h_im) return (jclass)&h_im_cls;
    return (jclass)&h_ctx_cls;
}

static jmethodID JNICALL get_method_id(JNIEnv *env, jclass cls, const char *name, const char *sig) {
    (void)env, (void)cls, (void)sig;
    return method(name);
}

static jobject JNICALL call_object_method_v(JNIEnv *env, jobject obj, jmethodID mid, va_list args) {
    (void)env, (void)obj, (void)args;
    if (is(mid, "getSystemService")) return fake_fail_system_service ? NULL : (jobject)&h_im;
    if (is(mid, "getInputDeviceIds")) return (jobject)&h_ids;
    if (is(mid, "getName") || is(mid, "getDescriptor")) return (jobject)&h_string;
    if (is(mid, "getClassLoader")) return (jobject)&h_loader;
    if (is(mid, "loadClass")) {
        if (fake_shim_present) return (jobject)&h_listener_cls;
        pending_exception = 1; // ClassNotFoundException
        return NULL;
    }
    return NULL;
}

static jobject JNICALL call_object_method(JNIEnv *env, jobject obj, jmethodID mid, ...) {
    va_list args;
    va_start(args, mid);
    jobject r = call_object_method_v(env, obj, mid, args);
    va_end(args);
    return r;
}

static jobject JNICALL call_static_object_method(JNIEnv *env, jclass cls, jmethodID mid, ...) {
    (void)env, (void)cls;
    if (is(mid, "getDevice")) return (jobject)&h_device;
    if (is(mid, "getMainLooper")) return (jobject)&h_looper;
    return NULL;
}

static jint JNICALL call_int_method(JNIEnv *env, jobject obj, jmethodID mid, ...) {
    (void)env, (void)obj;
    return is(mid, "getSources") ? (0x00000401 | 0x01000010) : 0;
}

static void JNICALL call_void_method(JNIEnv *env, jobject obj, jmethodID mid, ...) {
    (void)env, (void)obj;
    if (is(mid, "registerInputDeviceListener")) fake_registrations++;
    if (is(mid, "unregisterInputDeviceListener")) fake_unregistrations++;
}

static jobject JNICALL new_object(JNIEnv *env, jclass cls, jmethodID mid, ...) {
    (void)env, (void)mid;
    if (cls == (jclass)&h_handler_cls) return (jobject)&h_handler;
    if (cls == (jclass)&h_listener_cls) return (jobject)&h_listener;
    return NULL;
}

static jobject JNICALL new_global_ref(JNIEnv *env, jobject obj) {
    (void)env;
    if (obj == NULL) return NULL;
    fake_live_global_refs++;
    return obj;
}

static void JNICALL delete_global_ref(JNIEnv *env, jobject obj) {
    (void)env;
    if (obj != NULL) fake_live_global_refs--;
}

static void JNICALL delete_local_ref(JNIEnv *env, jobject obj) { (void)env, (void)obj; }
static jboolean JNICALL exception_check(JNIEnv *env) { (void)env; return pending_exception ? JNI_TRUE : JNI_FALSE; }
static void JNICALL exception_clear(JNIEnv *env) { (void)env; pending_exception = 0; }
static jstring JNICALL new_string_utf(JNIEnv *env, const char *s) { (void)env, (void)s; return (jstring)&h_string; }
static const char *JNICALL get_string_utf_chars(JNIEnv *env, jstring s, jboolean *copy) {
    (void)env, (void)s;
    if (copy) *copy = JNI_FALSE;
    return "fake pad";
}
static void JNICALL release_string_utf_chars(JNIEnv *env, jstring s, const char *c) { (void)env, (void)s, (void)c; }
static jsize JNICALL get_array_length(JNIEnv *env, jarray a) { (void)env, (void)a; return 1; }
static jint *JNICALL get_int_array_elements(JNIEnv *env, jintArray a, jboolean *copy) {
    (void)env, (void)a;
    if (copy) *copy = JNI_FALSE;
    return device_ids;
}
static void JNICALL release_int_array_elements(JNIEnv *env, jintArray a, jint *e, jint mode) { (void)env, (void)a, (void)e, (void)mode; }
static jint JNICALL register_natives(JNIEnv *env, jclass cls, const JNINativeMethod *m, jint n) { (void)env, (void)cls, (void)m, (void)n; return 0; }

static struct JNINativeInterface env_table;
static JNIEnv fake_env = &env_table;

static jint JNICALL get_env(JavaVM *vm, void **out, jint version) {
    (void)vm, (void)version;
    if (!attached) return JNI_EDETACHED;
    *out = &fake_env;
    return JNI_OK;
}

static jint JNICALL attach_current_thread(JavaVM *vm, JNIEnv **out, void *args) {
    (void)vm, (void)args;
    if (fake_fail_attach) return JNI_ERR;
    attached = 1;
    *out = &fake_env;
    return JNI_OK;
}

static jint JNICALL detach_current_thread(JavaVM *vm) {
    (void)vm;
    attached = 0;
    return JNI_OK;
}

static struct JNIInvokeInterface vm_table;
static JavaVM fake_vm = &vm_table;
static ANativeActivity fake_activity;

// Reset every control and counter, and return the activity to pass to init.
const void *fake_jni_reset(void) {
    memset(&env_table, 0, sizeof env_table);
    env_table.FindClass = find_class;
    env_table.GetObjectClass = get_object_class;
    env_table.GetMethodID = get_method_id;
    env_table.GetStaticMethodID = get_method_id;
    env_table.CallObjectMethod = call_object_method;
    env_table.CallObjectMethodV = call_object_method_v;
    env_table.CallStaticObjectMethod = call_static_object_method;
    env_table.CallIntMethod = call_int_method;
    env_table.CallVoidMethod = call_void_method;
    env_table.NewObject = new_object;
    env_table.NewGlobalRef = new_global_ref;
    env_table.DeleteGlobalRef = delete_global_ref;
    env_table.DeleteLocalRef = delete_local_ref;
    env_table.ExceptionCheck = exception_check;
    env_table.ExceptionClear = exception_clear;
    env_table.NewStringUTF = new_string_utf;
    env_table.GetStringUTFChars = get_string_utf_chars;
    env_table.ReleaseStringUTFChars = release_string_utf_chars;
    env_table.GetArrayLength = get_array_length;
    env_table.GetIntArrayElements = get_int_array_elements;
    env_table.ReleaseIntArrayElements = release_int_array_elements;
    env_table.RegisterNatives = register_natives;
    memset(&vm_table, 0, sizeof vm_table);
    vm_table.GetEnv = get_env;
    vm_table.AttachCurrentThread = attach_current_thread;
    vm_table.DetachCurrentThread = detach_current_thread;

    fake_fail_attach = fake_fail_input_device = fake_fail_system_service = 0;
    fake_shim_present = 0;
    fake_live_global_refs = fake_registrations = fake_unregistrations = 0;
    fake_devices_added = 0;
    pending_exception = 0;
    attached = 0;
    fake_activity.vm = &fake_vm;
    fake_activity.clazz = (jobject)&h_activity;
    return &fake_activity;
}

// The glue's callback into Zig, recorded here instead.
int labelle_gamepad_android_device_added(int device_id, int sources, const char *name_ptr,
                                         size_t name_len, const char *descriptor_ptr,
                                         size_t descriptor_len) {
    (void)device_id, (void)sources, (void)name_ptr, (void)name_len, (void)descriptor_ptr,
        (void)descriptor_len;
    fake_devices_added++;
    return 1;
}

void labelle_gamepad_android_device_removed(int device_id) { (void)device_id; }
