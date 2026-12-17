// Android gamepad DETECTION glue for labelle-gamepad's Android source.
//
// Moved from labelle-android-gamepad `src/android_gamepad_jni.c`
// (labelle-assembler#248, live deltas #258) into the plugin
// (labelle-gamepad#4). The JNI logic is unchanged. What changed in the move:
//
//   * Every global symbol carries the plugin's own `labelle_gamepad_android_`
//     prefix. Backends that still link labelle-android-gamepad (labelle-bgfx
//     before Phase D of labelle-gamepad#1) define the old names, and core
//     still exports `labelle_android_on_device_*`; both can sit in the same
//     .so as this file without a duplicate-symbol link error.
//   * The two Zig callbacks are now one pair, implemented in `android.zig`:
//     the hotplug registry plus the state module's quirk seeding.
//   * The Java shim's native methods are bound with RegisterNatives only,
//     so the C functions are `static` (no global `Java_*` symbols), and the
//     shim lives in its own package, `com.labelle.gamepad`.
//
// Bridges the running ANativeActivity to Android's InputManager via JNI so the
// plugin's Android source can emit hotplug/identity events.
// DETECTION / REMOVAL / IDENTITY only: button/axis state comes from the
// AInputEvent listener (`android.zig`, through core's `core.android` seam).
//
// Why C and not Zig: the JNI reflection path walks the InputManager /
// InputDevice Java API entirely through `(*env)->...` vtable calls. Writing
// that in C keeps it ABI-robust across NDK versions and keeps the Zig source
// free of the JNINativeInterface vtable transcription.
//
// ── Three discovery paths, one presence set ────────────────────────────────
// Live connect/disconnect deltas after launch are delivered by whichever of
// these paths is available:
//
//   1. Startup enumeration — `getInputDeviceIds()` at init. Always runs. Sees
//      only what is already connected.
//   2. Java InputDeviceListener (#258) — the in-APK `LabelleInputDeviceListener`
//      shim (`java/com/labelle/gamepad/`), registered via
//      `registerInputDeviceListener`. Delivers deltas the instant they happen.
//      Requires the APK to ship the class (classes.dex +
//      `android:hasCode="true"`), which needs a labelle-cli packaging step that
//      does not exist yet — so this path is attempted and silently skipped when
//      the class is absent.
//   3. Polling re-enumeration (#258) — `labelle_gamepad_android_poll()`, called
//      (throttled) from the Zig `pollEvents`. Diffs the current device set
//      against what we last reported. Works TODAY in a code-free APK with no
//      Java, at poll cadence. `labelle_gamepad_android_listener_active()` lets
//      the caller skip polling when path 2 is live.
//
// All three funnel through a shared `g_known_ids` set so a device is reported
// `connected` / `disconnected` exactly once regardless of which path observed
// the change.
//
// Everything is wrapped in `#ifdef __ANDROID__` so the translation unit is an
// empty object on every other target. The plugin's build hook
// (`plugin.hook.zig`) only adds it to Android builds anyway.
//
// ON-DEVICE STATUS: this compiles/cross-compiles for the Android NDK target.
// The JNI logic itself — RegisterNatives binding, registerInputDeviceListener
// attachment, and the poll diff against real hotplug — can only be validated on
// a real device / emulator.

#ifdef __ANDROID__

#include <jni.h>
#include <android/native_activity.h>
#include <android/input.h>
#include <pthread.h>
#include <string.h>

// ── Callbacks implemented in Zig (android.zig `export`s) ───────────────────
// `added` registers the pad in the hotplug registry and seeds the state
// module's axis-routing quirk from its name; `removed` drops both. Called on
// whichever thread observed the change (the Zig side locks).
//
// Weak: the build hook adds this file to every Android build of a game that
// declares the plugin, but the Zig side only exists when the Android source is
// compiled in (not with `.source = .none`). Then nothing calls into this file
// and the unresolved weak references stay NULL instead of failing the link.
//
// `added` returns 0 when the Zig side has no free record for the pad. The id
// is then NOT marked known, so the next re-enumeration offers it again.
extern int labelle_gamepad_android_device_added(int device_id, int sources,
                                                 const char *name_ptr, size_t name_len,
                                                 const char *descriptor_ptr,
                                                 size_t descriptor_len)
    __attribute__((weak));
extern void labelle_gamepad_android_device_removed(int device_id)
    __attribute__((weak));

// ── Module state ────────────────────────────────────────────────────────────
static JavaVM *g_vm = NULL;
static jobject g_input_manager = NULL; // global ref to the InputManager
static jobject g_listener = NULL;       // global ref to our InputDeviceListener
static jobject g_handler = NULL;         // global ref to the main-Looper Handler
static int g_listener_active = 0;        // 1 once registerInputDeviceListener won

// Cached classes/methods resolved once in init.
static jclass g_input_device_cls = NULL; // android.view.InputDevice
static jmethodID g_mid_get_device = NULL;  // InputDevice.getDevice(int)
static jmethodID g_mid_get_name = NULL;     // InputDevice.getName()
static jmethodID g_mid_get_descriptor = NULL; // InputDevice.getDescriptor()
static jmethodID g_mid_get_sources = NULL;     // InputDevice.getSources()

// ── Presence set shared by all three discovery paths ────────────────────────
// The gamepad device ids we have already reported as connected. Startup
// enumeration, the Java listener, and the polling fallback all reconcile against
// this so no `connected`/`disconnected` is emitted twice for one id. Android
// exposes only a handful of input devices at once, so a small fixed array is
// ample (kept larger than MAX_DEVICES to tolerate transient churn).
//
// The listener callbacks run on the main Looper while init, the polling
// fallback and shutdown run on the game thread, and the Zig side may poll
// while the listener is active (to re-offer a device it refused). Every
// reconcile therefore holds `g_known_lock`.
#define LBL_MAX_TRACKED 32
static jint g_known_ids[LBL_MAX_TRACKED];
static int g_known_count = 0;
static pthread_mutex_t g_known_lock = PTHREAD_MUTEX_INITIALIZER;

static int lbl_is_known(jint id) {
    for (int i = 0; i < g_known_count; i++) {
        if (g_known_ids[i] == id) return 1;
    }
    return 0;
}

static void lbl_add_known(jint id) {
    if (lbl_is_known(id)) return;
    if (g_known_count < LBL_MAX_TRACKED) {
        g_known_ids[g_known_count++] = id;
    }
}

static void lbl_remove_known(jint id) {
    for (int i = 0; i < g_known_count; i++) {
        if (g_known_ids[i] == id) {
            g_known_ids[i] = g_known_ids[g_known_count - 1];
            g_known_count--;
            return;
        }
    }
}

// android.view.InputDevice SOURCE_* bitmasks. A device's getSources() is a
// bitmask; the low byte is the broad class. We only care about real
// controllers — gamepad / joystick — so we can skip the keyboard, touchscreen,
// d-pad-only remotes and other system input devices that getInputDeviceIds()
// also returns. Mirrors `classifySources` in `android.zig`; keep the constants
// in lockstep.
#define LBL_SOURCE_GAMEPAD 0x00000401
#define LBL_SOURCE_JOYSTICK 0x01000010

static int is_gamepad_sources(jint sources) {
    return ((sources & LBL_SOURCE_GAMEPAD) == LBL_SOURCE_GAMEPAD) ||
           ((sources & LBL_SOURCE_JOYSTICK) == LBL_SOURCE_JOYSTICK);
}

// probe_and_emit_add results.
#define LBL_PROBE_FAILED (-1) // inconclusive (JNI failure): keep what we know
#define LBL_PROBE_NOT_PAD 0   // gone, or no gamepad/joystick sources
#define LBL_PROBE_PAD 1       // a gamepad/joystick (known, added or refused)

// Resolve InputDevice metadata for `device_id`; if it is a gamepad we have not
// reported yet, emit a `connected` and seed its state. Returns LBL_PROBE_PAD if
// the device exposes gamepad/joystick sources (whether or not it was newly
// added), LBL_PROBE_NOT_PAD if it is gone or not a controller, and
// LBL_PROBE_FAILED if the lookup itself failed, so callers do not take a
// failed probe for a lost pad. Idempotent: calling it repeatedly for a live
// pad emits at most one add. Call with `g_known_lock` held.
static int probe_and_emit_add(JNIEnv *env, jint device_id) {
    // All cached method IDs must be present — calling a NULL jmethodID is UB.
    if (!g_input_device_cls || !g_mid_get_device || !g_mid_get_name ||
        !g_mid_get_descriptor || !g_mid_get_sources) {
        return LBL_PROBE_FAILED;
    }
    jobject device = (*env)->CallStaticObjectMethod(
        env, g_input_device_cls, g_mid_get_device, device_id);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return LBL_PROBE_FAILED;
    }
    if (device == NULL) {
        return LBL_PROBE_NOT_PAD; // no such device any more
    }

    jint sources = (*env)->CallIntMethod(env, device, g_mid_get_sources);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, device);
        return LBL_PROBE_FAILED;
    }

    // getInputDeviceIds() returns ALL input devices (keyboards, touchscreens,
    // power buttons, the virtual keyboard, …), not just controllers. Forwarding
    // those as `gamepad_connected` makes the HUD list system devices instead of
    // the pad. Only emit for devices that actually expose gamepad/joystick
    // sources. (The engine also carries source_class, but it does not filter on
    // emit, so we gate here at the discovery point.)
    if (!is_gamepad_sources(sources)) {
        (*env)->DeleteLocalRef(env, device);
        return LBL_PROBE_NOT_PAD;
    }

    // Already reported — nothing to emit, but it IS a gamepad, so report that so
    // the "changed" path does not mistake it for a removal.
    if (lbl_is_known(device_id)) {
        (*env)->DeleteLocalRef(env, device);
        return LBL_PROBE_PAD;
    }

    jstring jname = (jstring)(*env)->CallObjectMethod(env, device, g_mid_get_name);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        jname = NULL;
    }
    jstring jdesc = (jstring)(*env)->CallObjectMethod(env, device, g_mid_get_descriptor);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        jdesc = NULL;
    }

    // GetStringUTFChars can throw (OutOfMemoryError); clear it before the
    // next JNI call, which is not allowed with an exception pending.
    const char *name = jname ? (*env)->GetStringUTFChars(env, jname, NULL) : NULL;
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        name = NULL;
    }
    const char *desc = jdesc ? (*env)->GetStringUTFChars(env, jdesc, NULL) : NULL;
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        desc = NULL;
    }

    // Registers the pad and seeds its axis-routing quirk from the name (#250).
    // Refused (no free record): leave it unknown so a later poll retries it.
    int accepted = 1;
    if (labelle_gamepad_android_device_added) {
        accepted = labelle_gamepad_android_device_added(
            (int)device_id, (int)sources,
            name ? name : "", name ? strlen(name) : 0,
            desc ? desc : "", desc ? strlen(desc) : 0);
    }
    if (accepted) {
        lbl_add_known(device_id);
    }

    if (name) (*env)->ReleaseStringUTFChars(env, jname, name);
    if (desc) (*env)->ReleaseStringUTFChars(env, jdesc, desc);
    (*env)->DeleteLocalRef(env, device);
    if (jname) (*env)->DeleteLocalRef(env, jname);
    if (jdesc) (*env)->DeleteLocalRef(env, jdesc);
    return LBL_PROBE_PAD;
}

// Emit a `disconnected` for `device_id` if we had reported it. No JNI metadata
// is needed (the id is enough), so this is safe from any thread/path.
static void emit_removed(jint device_id) {
    if (!lbl_is_known(device_id)) {
        return;
    }
    lbl_remove_known(device_id);
    if (labelle_gamepad_android_device_removed) {
        labelle_gamepad_android_device_removed((int)device_id);
    }
}

// ── JNI native callbacks for the registered InputDeviceListener (#258) ──────
//
// Bound to `LabelleInputDeviceListener`'s three `native` methods via
// RegisterNatives in register_listener() — `static`, so no global `Java_*`
// symbol can clash with another copy of this glue. They run on the main Looper
// (the Handler we register with), NOT the game thread. Each just reconciles
// the one id through the shared presence set.
static void JNICALL
lbl_native_on_device_added(
    JNIEnv *env, jobject thiz, jint device_id) {
    (void)thiz;
    pthread_mutex_lock(&g_known_lock);
    probe_and_emit_add(env, device_id);
    pthread_mutex_unlock(&g_known_lock);
}

static void JNICALL
lbl_native_on_device_removed(
    JNIEnv *env, jobject thiz, jint device_id) {
    (void)env;
    (void)thiz;
    pthread_mutex_lock(&g_known_lock);
    emit_removed(device_id);
    pthread_mutex_unlock(&g_known_lock);
}

static void JNICALL
lbl_native_on_device_changed(
    JNIEnv *env, jobject thiz, jint device_id) {
    // A changed device may have gained OR lost gamepad sources. Reconcile: if it
    // is a gamepad, ensure it is reported (probe_and_emit_add adds it if new); if
    // it is no longer a gamepad but we had reported it, treat the change as a
    // removal. A failed probe proves nothing, so it keeps the pad.
    (void)thiz;
    pthread_mutex_lock(&g_known_lock);
    if (probe_and_emit_add(env, device_id) == LBL_PROBE_NOT_PAD) {
        emit_removed(device_id);
    }
    pthread_mutex_unlock(&g_known_lock);
}

// ── Thread attachment ───────────────────────────────────────────────────────
// The game thread (native_app_glue's android_main pthread) is not a Java
// thread: lbl_get_env attaches it to the VM. A thread this file attached must
// be detached again before it exits, or ART aborts ("Native thread exiting
// without having called DetachCurrentThread") and leaves a tombstone on quit
// or activity recreation. Two paths detach it:
//   * labelle_gamepad_android_shutdown, when it runs on the attached thread;
//   * a pthread key destructor, when the thread exits without shutdown.
// The key's value is the JavaVM the thread was attached to; NULL (the
// default) means "not attached by us", so threads that were already Java
// threads, or that shutdown already detached, are left alone.
static pthread_key_t g_attach_key;
static pthread_once_t g_attach_key_once = PTHREAD_ONCE_INIT;
static int g_attach_key_ok = 0;

static void lbl_detach_on_thread_exit(void *value) {
    JavaVM *vm = (JavaVM *)value;
    if (vm != NULL) {
        (*vm)->DetachCurrentThread(vm);
    }
}

static void lbl_create_attach_key(void) {
    g_attach_key_ok = pthread_key_create(&g_attach_key, lbl_detach_on_thread_exit) == 0;
}

// Detach the calling thread if lbl_get_env attached it. Must run with no
// local references or Java frames of ours left on this thread.
static void lbl_detach_if_attached(void) {
    if (!g_attach_key_ok) {
        return;
    }
    JavaVM *vm = (JavaVM *)pthread_getspecific(g_attach_key);
    if (vm != NULL) {
        pthread_setspecific(g_attach_key, NULL);
        (*vm)->DetachCurrentThread(vm);
    }
}

// Obtain a JNIEnv valid on the CURRENT thread. A backend may run init / the
// frame loop on its own thread, where the activity's stored env is INVALID —
// using it makes every JNI call silently fail (labelle-engine#261). Attach to
// the VM to get a thread-correct env, and remember to detach it (above).
// Returns NULL when the thread cannot be attached.
static JNIEnv *lbl_get_env(void) {
    if (g_vm == NULL) {
        return NULL;
    }
    JNIEnv *env = NULL;
    jint rc = (*g_vm)->GetEnv(g_vm, (void **)&env, JNI_VERSION_1_6);
    if (rc == JNI_OK) {
        return env;
    }
    if (rc != JNI_EDETACHED) {
        return NULL;
    }
    pthread_once(&g_attach_key_once, lbl_create_attach_key);
    if (!g_attach_key_ok) {
        // Without the key nothing could detach this thread on exit: do not
        // attach it at all (no hotplug beats an abort on quit).
        return NULL;
    }
    env = NULL;
    if ((*g_vm)->AttachCurrentThread(g_vm, &env, NULL) != JNI_OK || env == NULL) {
        return NULL;
    }
    if (pthread_setspecific(g_attach_key, g_vm) != 0) {
        // Nothing could detach this thread later: undo the attach now.
        (*g_vm)->DetachCurrentThread(g_vm);
        return NULL;
    }
    return env;
}

// Enumerate the devices present at startup and emit a `connected` for each.
static void enumerate_existing(JNIEnv *env) {
    if (!g_input_manager) {
        return;
    }
    jclass im_cls = (*env)->GetObjectClass(env, g_input_manager);
    if (im_cls == NULL) {
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
        }
        return;
    }
    jmethodID mid_ids = (*env)->GetMethodID(env, im_cls, "getInputDeviceIds", "()[I");
    if (!mid_ids) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, im_cls);
        return;
    }
    jintArray ids = (jintArray)(*env)->CallObjectMethod(env, g_input_manager, mid_ids);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }
    if (ids == NULL) {
        (*env)->DeleteLocalRef(env, im_cls);
        return;
    }
    jsize n = (*env)->GetArrayLength(env, ids);
    jint *elems = (*env)->GetIntArrayElements(env, ids, NULL);
    if (elems != NULL) {
        pthread_mutex_lock(&g_known_lock);
        for (jsize i = 0; i < n; i++) {
            probe_and_emit_add(env, elems[i]);
        }
        pthread_mutex_unlock(&g_known_lock);
        (*env)->ReleaseIntArrayElements(env, ids, elems, JNI_ABORT);
    }
    (*env)->DeleteLocalRef(env, ids);
    (*env)->DeleteLocalRef(env, im_cls);
}

static void lbl_clear_exception(JNIEnv *env) {
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }
}

// Cache the InputDevice static/instance methods used by probe_and_emit_add.
//
// Safe to run again after a partial failure (#29): a class already cached is
// reused, never re-referenced, so a retry neither leaks nor overwrites a
// global ref. The method ids are looked up again; they are plain values.
static int input_device_methods_ready(void) {
    return g_input_device_cls && g_mid_get_device && g_mid_get_name &&
           g_mid_get_descriptor && g_mid_get_sources;
}

static void cache_input_device_methods(JNIEnv *env) {
    if (input_device_methods_ready()) {
        return;
    }
    // Only this (setup) thread writes the class and the ids, so reading them
    // here without the lock is safe. The listener callbacks read them under
    // `g_known_lock`, and on a retry they may already be live (#29): look
    // everything up into locals and publish the class and the four ids
    // together, under the lock, so a callback never sees a half-updated set.
    jclass cls = g_input_device_cls;
    int fresh_cls = 0;
    if (cls == NULL) {
        jclass local = (*env)->FindClass(env, "android/view/InputDevice");
        if (local == NULL) {
            (*env)->ExceptionClear(env);
            return;
        }
        cls = (jclass)(*env)->NewGlobalRef(env, local);
        (*env)->DeleteLocalRef(env, local);
        if (cls == NULL) {
            if ((*env)->ExceptionCheck(env)) {
                (*env)->ExceptionClear(env);
            }
            return;
        }
        fresh_cls = 1;
    }
    // A failed GetStaticMethodID/GetMethodID throws NoSuchMethodError; clear
    // it after EACH lookup, since no JNI call may run with one pending. A
    // failed lookup leaves its id NULL, and probe_and_emit_add refuses to run
    // with any NULL id.
    jmethodID get_device = (*env)->GetStaticMethodID(
        env, cls, "getDevice", "(I)Landroid/view/InputDevice;");
    lbl_clear_exception(env);
    jmethodID get_name = (*env)->GetMethodID(
        env, cls, "getName", "()Ljava/lang/String;");
    lbl_clear_exception(env);
    jmethodID get_descriptor = (*env)->GetMethodID(
        env, cls, "getDescriptor", "()Ljava/lang/String;");
    lbl_clear_exception(env);
    jmethodID get_sources = (*env)->GetMethodID(
        env, cls, "getSources", "()I");
    lbl_clear_exception(env);

    // Published under the lock the callbacks read them under, and shutdown
    // frees the class under (see shutdown_with_env).
    pthread_mutex_lock(&g_known_lock);
    if (fresh_cls) {
        g_input_device_cls = cls;
    }
    g_mid_get_device = get_device;
    g_mid_get_name = get_name;
    g_mid_get_descriptor = get_descriptor;
    g_mid_get_sources = get_sources;
    pthread_mutex_unlock(&g_known_lock);
}

// Acquire the InputManager via Context.getSystemService(Context.INPUT_SERVICE).
// A no-op once acquired, so a retry (#29) never takes a second global ref.
static void acquire_input_manager(JNIEnv *env, jobject activity) {
    if (g_input_manager != NULL) {
        return;
    }
    jclass ctx_cls = (*env)->GetObjectClass(env, activity);
    if (ctx_cls == NULL) {
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
        }
        return;
    }
    jmethodID mid_get_service = (*env)->GetMethodID(
        env, ctx_cls, "getSystemService",
        "(Ljava/lang/String;)Ljava/lang/Object;");
    if (!mid_get_service) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, ctx_cls);
        return;
    }
    // Context.INPUT_SERVICE == "input"
    jstring svc = (*env)->NewStringUTF(env, "input");
    if (svc == NULL) {
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
        }
        (*env)->DeleteLocalRef(env, ctx_cls);
        return;
    }
    jobject im = (*env)->CallObjectMethod(env, activity, mid_get_service, svc);
    // getSystemService can throw; clear before any later JNI call relies on a
    // clean env, otherwise enumerate_existing / FindClass would misbehave.
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }
    if (im != NULL) {
        g_input_manager = (*env)->NewGlobalRef(env, im);
        (*env)->DeleteLocalRef(env, im);
    }
    (*env)->DeleteLocalRef(env, svc);
    (*env)->DeleteLocalRef(env, ctx_cls);
}

// Build a Handler bound to the main Looper, so registerInputDeviceListener
// delivers callbacks on the main thread (the render thread has no Looper).
// Returns a LOCAL ref (caller promotes/deletes), or NULL on failure — in which
// case the caller passes NULL to registerInputDeviceListener (Android then uses
// the calling thread's Looper, which may fail; the poll path remains as backup).
static jobject make_main_handler(JNIEnv *env) {
    jclass looper_cls = (*env)->FindClass(env, "android/os/Looper");
    if (looper_cls == NULL) {
        (*env)->ExceptionClear(env);
        return NULL;
    }
    jmethodID mid_main = (*env)->GetStaticMethodID(
        env, looper_cls, "getMainLooper", "()Landroid/os/Looper;");
    jobject looper = mid_main
        ? (*env)->CallStaticObjectMethod(env, looper_cls, mid_main)
        : NULL;
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        looper = NULL;
    }
    (*env)->DeleteLocalRef(env, looper_cls);
    if (looper == NULL) {
        return NULL;
    }

    jclass handler_cls = (*env)->FindClass(env, "android/os/Handler");
    if (handler_cls == NULL) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, looper);
        return NULL;
    }
    jmethodID ctor = (*env)->GetMethodID(
        env, handler_cls, "<init>", "(Landroid/os/Looper;)V");
    jobject handler = ctor
        ? (*env)->NewObject(env, handler_cls, ctor, looper)
        : NULL;
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        handler = NULL;
    }
    (*env)->DeleteLocalRef(env, handler_cls);
    (*env)->DeleteLocalRef(env, looper);
    return handler;
}

// Load an APK class by its binary name ("com.example.Foo") through the
// activity's own class loader (labelle-gamepad#21). This thread was attached
// with AttachCurrentThread, so a plain FindClass here resolves against the
// SYSTEM class loader, which never sees the app's classes.dex: the shim would
// read as absent even when packaged. Returns a local ref, or NULL with no
// exception pending.
static jclass load_app_class(JNIEnv *env, jobject activity, const char *name) {
    if (activity == NULL) {
        return NULL;
    }
    jclass result = NULL;
    jclass activity_cls = (*env)->GetObjectClass(env, activity);
    jmethodID mid_get_loader = activity_cls
        ? (*env)->GetMethodID(env, activity_cls, "getClassLoader",
                              "()Ljava/lang/ClassLoader;")
        : NULL;
    jobject loader = mid_get_loader
        ? (*env)->CallObjectMethod(env, activity, mid_get_loader)
        : NULL;
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        loader = NULL;
    }
    if (loader != NULL) {
        jclass loader_cls = (*env)->FindClass(env, "java/lang/ClassLoader");
        jmethodID mid_load = loader_cls
            ? (*env)->GetMethodID(env, loader_cls, "loadClass",
                                  "(Ljava/lang/String;)Ljava/lang/Class;")
            : NULL;
        jstring jname = mid_load ? (*env)->NewStringUTF(env, name) : NULL;
        if (jname != NULL) {
            result = (jclass)(*env)->CallObjectMethod(env, loader, mid_load, jname);
            (*env)->DeleteLocalRef(env, jname);
        }
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env); // ClassNotFoundException: not packaged
            result = NULL;
        }
        if (loader_cls) {
            (*env)->DeleteLocalRef(env, loader_cls);
        }
        (*env)->DeleteLocalRef(env, loader);
    } else if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }
    if (activity_cls) {
        (*env)->DeleteLocalRef(env, activity_cls);
    }
    return result;
}

// Register the in-APK LabelleInputDeviceListener shim (#258). No-op (leaving the
// poll fallback as the only live path) when the class is absent — which is the
// case until labelle-cli ships the classes.dex packaging step. Sets
// g_listener_active on success. The class is resolved through the activity's
// class loader (#21); FindClass is only a fallback, for a thread that happens
// to carry the app loader already.
//
// Runs its registration at most once per session: once the listener object
// exists (registered or not), a setup retry (#29) leaves it alone, so it
// never leaks a second global ref or registers twice. An absent shim leaves
// nothing behind, and a retry simply looks again.
static void register_listener(JNIEnv *env, jobject activity) {
    if (g_input_manager == NULL) {
        return; // nothing to register with; polling has nothing to read either
    }
    if (g_listener != NULL) {
        return;
    }
    jclass listener_cls = load_app_class(
        env, activity, "com.labelle.gamepad.LabelleInputDeviceListener");
    if (listener_cls == NULL) {
        listener_cls = (*env)->FindClass(
            env, "com/labelle/gamepad/LabelleInputDeviceListener");
    }
    if (listener_cls == NULL) {
        (*env)->ExceptionClear(env);
        return; // no helper class — startup enumeration + polling only
    }

    static const JNINativeMethod methods[] = {
        {"nativeOnDeviceAdded", "(I)V",
         (void *)lbl_native_on_device_added},
        {"nativeOnDeviceRemoved", "(I)V",
         (void *)lbl_native_on_device_removed},
        {"nativeOnDeviceChanged", "(I)V",
         (void *)lbl_native_on_device_changed},
    };
    if ((*env)->RegisterNatives(env, listener_cls, methods, 3) < 0) {
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
        }
        (*env)->DeleteLocalRef(env, listener_cls);
        return;
    }

    jmethodID ctor = (*env)->GetMethodID(env, listener_cls, "<init>", "()V");
    if (!ctor) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, listener_cls);
        return;
    }
    jobject listener = (*env)->NewObject(env, listener_cls, ctor);
    if (listener == NULL || (*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, listener_cls);
        return;
    }
    g_listener = (*env)->NewGlobalRef(env, listener);
    (*env)->DeleteLocalRef(env, listener);

    jobject handler = make_main_handler(env); // may be NULL

    jclass im_cls = (*env)->GetObjectClass(env, g_input_manager);
    jmethodID mid_reg = im_cls
        ? (*env)->GetMethodID(
              env, im_cls, "registerInputDeviceListener",
              "(Landroid/hardware/input/InputManager$InputDeviceListener;"
              "Landroid/os/Handler;)V")
        : NULL;
    if (mid_reg) {
        (*env)->CallVoidMethod(env, g_input_manager, mid_reg, g_listener, handler);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
        } else {
            g_listener_active = 1;
        }
    } else if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }

    if (handler) {
        g_handler = (*env)->NewGlobalRef(env, handler);
        (*env)->DeleteLocalRef(env, handler);
    }
    if (im_cls) {
        (*env)->DeleteLocalRef(env, im_cls);
    }
    (*env)->DeleteLocalRef(env, listener_cls);
}

// Returns 1 when discovery is ready: this thread is attached, the
// InputDevice methods are cached and an InputManager was acquired. The Java
// shim is optional (an absent one leaves polling as the live path, which is
// still ready). Returns 0 otherwise; the caller retries later (#29), and a
// retry keeps what an earlier attempt set up.
int labelle_gamepad_android_init(const void *activity_ptr) {
    if (activity_ptr == NULL) {
        return 0;
    }
    const ANativeActivity *activity = (const ANativeActivity *)activity_ptr;
    g_vm = activity->vm;

    // Attach the current thread to the VM to obtain a JNIEnv valid HERE (see
    // lbl_get_env / labelle-engine#261). There is no fallback to
    // `activity->env`: that env belongs to the main (UI) thread and must never
    // be used from the game thread.
    JNIEnv *env = lbl_get_env();
    if (env == NULL) {
        return 0;
    }

    cache_input_device_methods(env);
    acquire_input_manager(env, activity->clazz);

    // Attach the Java listener for live deltas when the shim class is present;
    // otherwise the polling fallback (labelle_gamepad_android_poll) carries them.
    // Register BEFORE enumerating: registration does not replay devices that
    // are already present, so a pad plugged in between an enumeration and the
    // registration would otherwise be reported by neither path.
    register_listener(env, activity->clazz);
    enumerate_existing(env);
    return input_device_methods_ready() && g_input_manager != NULL;
}

// Polling re-enumeration fallback (#258). Re-reads getInputDeviceIds() and
// reconciles it against the reported set, emitting connect/disconnect deltas.
// Idempotent and cheap enough to call each frame; the caller may throttle it
// (or skip it when labelle_gamepad_android_listener_active() is true). Safe to
// call before init (no-op) and from the game thread (attaches its own env).
// Returns 1 when the reconcile completed, 0 when it could not run or could
// not read the device list (the caller may retry).
static int poll_locked(JNIEnv *env) {
    jclass im_cls = (*env)->GetObjectClass(env, g_input_manager);
    if (im_cls == NULL) {
        lbl_clear_exception(env);
        return 0;
    }
    jmethodID mid_ids = (*env)->GetMethodID(env, im_cls, "getInputDeviceIds", "()[I");
    if (!mid_ids) {
        lbl_clear_exception(env);
        (*env)->DeleteLocalRef(env, im_cls);
        return 0;
    }
    jintArray ids = (jintArray)(*env)->CallObjectMethod(env, g_input_manager, mid_ids);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, im_cls);
        return 0;
    }
    if (ids == NULL) {
        (*env)->DeleteLocalRef(env, im_cls);
        return 0;
    }
    jsize n = (*env)->GetArrayLength(env, ids);
    jint *elems = (*env)->GetIntArrayElements(env, ids, NULL);
    if (elems == NULL) {
        lbl_clear_exception(env);
        (*env)->DeleteLocalRef(env, ids);
        (*env)->DeleteLocalRef(env, im_cls);
        return 0;
    }

    // Removal sweep: any known id absent from the fresh enumeration is gone. A
    // disconnected controller drops out of getInputDeviceIds(). Collect first,
    // then emit — emit_removed() mutates g_known_ids, so we must not iterate it
    // while it changes.
    jint to_remove[LBL_MAX_TRACKED];
    int rm = 0;
    for (int i = 0; i < g_known_count; i++) {
        jint kid = g_known_ids[i];
        int still = 0;
        for (jsize j = 0; j < n; j++) {
            if (elems[j] == kid) {
                still = 1;
                break;
            }
        }
        if (!still && rm < LBL_MAX_TRACKED) {
            to_remove[rm++] = kid;
        }
    }
    for (int i = 0; i < rm; i++) {
        emit_removed(to_remove[i]);
    }

    // Addition sweep: probe every current id; probe_and_emit_add() no-ops for
    // non-gamepads and already-known pads, so only genuine new pads emit. A
    // known id that is no longer a gamepad (it kept its id but lost its
    // GAMEPAD/JOYSTICK sources) is removed, as in the listener's "changed"
    // path; emit_removed() no-ops for ids we never reported. A failed probe
    // keeps the pad and makes the reconcile incomplete.
    int complete = 1;
    for (jsize j = 0; j < n; j++) {
        int r = probe_and_emit_add(env, elems[j]);
        if (r == LBL_PROBE_NOT_PAD) {
            emit_removed(elems[j]);
        } else if (r == LBL_PROBE_FAILED) {
            complete = 0;
        }
    }

    (*env)->ReleaseIntArrayElements(env, ids, elems, JNI_ABORT);
    (*env)->DeleteLocalRef(env, ids);
    (*env)->DeleteLocalRef(env, im_cls);
    return complete;
}

int labelle_gamepad_android_poll(void) {
    if (g_input_manager == NULL) {
        return 0;
    }
    JNIEnv *env = lbl_get_env();
    if (env == NULL) {
        return 0;
    }
    // Hold the lock from the snapshot to the end of the reconcile: a listener
    // add between reading the id list and sweeping it would otherwise be
    // removed again as "absent".
    pthread_mutex_lock(&g_known_lock);
    int complete = poll_locked(env);
    pthread_mutex_unlock(&g_known_lock);
    return complete;
}

// 1 when the Java InputDeviceListener is attached and delivering live deltas, so
// the caller can skip or throttle the polling fallback. 0 otherwise (poll each
// frame to catch hotplug).
int labelle_gamepad_android_listener_active(void) {
    return g_listener_active;
}

static void shutdown_with_env(JNIEnv *env);

void labelle_gamepad_android_shutdown(void) {
    if (g_vm == NULL) {
        return;
    }
    JNIEnv *env = NULL;
    if ((*g_vm)->GetEnv(g_vm, (void **)&env, JNI_VERSION_1_6) == JNI_OK && env != NULL) {
        shutdown_with_env(env);
    }
    // Last JNI use from this thread: detach it if lbl_get_env attached it.
    lbl_detach_if_attached();
    g_vm = NULL;
}

static void shutdown_with_env(JNIEnv *env) {
    if (g_listener_active && g_input_manager && g_listener) {
        jclass im_cls = (*env)->GetObjectClass(env, g_input_manager);
        jmethodID mid_unreg = im_cls
            ? (*env)->GetMethodID(
                  env, im_cls, "unregisterInputDeviceListener",
                  "(Landroid/hardware/input/InputManager$InputDeviceListener;)V")
            : NULL;
        if (mid_unreg) {
            (*env)->CallVoidMethod(env, g_input_manager, mid_unreg, g_listener);
        }
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
        }
        if (im_cls) {
            (*env)->DeleteLocalRef(env, im_cls);
        }
        g_listener_active = 0;
    }
    if (g_handler) {
        (*env)->DeleteGlobalRef(env, g_handler);
        g_handler = NULL;
    }
    if (g_listener) {
        (*env)->DeleteGlobalRef(env, g_listener);
        g_listener = NULL;
    }
    if (g_input_manager) {
        (*env)->DeleteGlobalRef(env, g_input_manager);
        g_input_manager = NULL;
    }
    // A listener callback already running holds g_known_lock while it calls
    // through the class (unregister does not wait for it). Free the class
    // under the lock; a callback that starts later sees NULL and bails out.
    pthread_mutex_lock(&g_known_lock);
    if (g_input_device_cls) {
        (*env)->DeleteGlobalRef(env, g_input_device_cls);
        g_input_device_cls = NULL;
    }
    g_mid_get_device = NULL;
    g_mid_get_name = NULL;
    g_mid_get_descriptor = NULL;
    g_mid_get_sources = NULL;
    g_known_count = 0;
    pthread_mutex_unlock(&g_known_lock);
}

#else  // !__ANDROID__

// Non-Android targets: provide the entry points as no-ops so the symbols
// resolve if (improbably) referenced, and the TU is never empty.
int labelle_gamepad_android_init(const void *activity_ptr) { (void)activity_ptr; return 0; }
int labelle_gamepad_android_poll(void) { return 0; }
int labelle_gamepad_android_listener_active(void) { return 0; }
void labelle_gamepad_android_shutdown(void) {}

#endif // __ANDROID__
