// Host stand-in for the NDK header, for tests/jni_harness only: the glue reads
// just `vm` and `clazz` from the activity.
#pragma once
#include <jni.h>

typedef struct ANativeActivity {
    void *callbacks;
    JavaVM *vm;
    JNIEnv *env;
    jobject clazz;
} ANativeActivity;
