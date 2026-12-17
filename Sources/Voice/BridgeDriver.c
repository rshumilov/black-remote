// A leased mono input. The server process never opens a physical device,
// an output stream, a socket, a file containing speech or a client HAL API.
#include <CoreAudio/AudioServerPlugIn.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <string.h>

#ifndef BR_LEAF
#error Specify the SHA-1 fingerprint of the Apple signing certificate
#endif

#define Vendor CFSTR("Black Remote")
#define DriverID CFSTR("org.blackremote.community.voice")
#define DeviceUID CFSTR("org.blackremote.community.voice.input")
#define Name CFSTR("Black Remote Microphone")
#define Plugin kAudioObjectPlugInObject
#define Global kAudioObjectPropertyScopeGlobal
#define Input kAudioObjectPropertyScopeInput
#define Output kAudioObjectPropertyScopeOutput
#define Unknown kAudioHardwareUnknownPropertyError
#define Invalid kAudioHardwareBadPropertySizeError
#define Denied kAudioDevicePermissionsError
#define Illegal kAudioHardwareIllegalOperationError

enum { Command = 'brVi', Protocol = 0x42525631, Open = 1, Renew, Close, Samples,
       Rate = 48000, Period = 16384, Capacity = 4800, Packet = 960 };
typedef struct {
    uint32_t version, action;
    uint8_t nonce[16];
    uint64_t sequence, sent;
    uint32_t generation, count;
} Header;
_Static_assert(sizeof(Header) == 48, "wire header");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2, "lock-free atomics");

static AudioServerPlugInHostRef host;
static dispatch_queue_t events;
static pthread_mutex_t state = PTHREAD_MUTEX_INITIALIZER;
static uint32_t nextID = 16;
static pid_t owner;
static uint8_t nonce[16];
static uint64_t serial;
static double ticksPerFrame;
static uint64_t millisecond;
static _Atomic uint32_t device, readers, generation;
static _Atomic bool enabled;
static _Atomic uint64_t expires, lastRead, anchor;
static atomic_flag busy = ATOMIC_FLAG_INIT;
static struct {
    uint32_t head, available, generation;
    uint64_t received;
    bool primed;
    float samples[Capacity];
} voice;

static bool authorized(pid_t pid) {
    if (pid < 2) return false;
    CFNumberRef p = CFNumberCreate(NULL, kCFNumberSInt32Type, &pid);
    const void *keys[] = { kSecGuestAttributePid }, *values[] = { p };
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    SecCodeRef code = NULL;
    SecRequirementRef req = NULL;
    CFStringRef policy = CFSTR("anchor apple generic and certificate leaf = H\"" BR_LEAF "\" and "
        "(identifier \"org.blackremote.community.host.voice\" or "
         "identifier \"org.blackremote.community.client.voice\")");
    bool ok = SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &code) == errSecSuccess
        && SecRequirementCreateWithString(policy, kSecCSDefaultFlags, &req) == errSecSuccess
        && SecCodeCheckValidity(code, kSecCSDefaultFlags, req) == errSecSuccess;
    if (req) CFRelease(req);
    if (code) CFRelease(code);
    CFRelease(attributes);
    CFRelease(p);
    return ok;
}

static bool reading(uint64_t now) {
    uint64_t t = atomic_load(&lastRead);
    return atomic_load(&device) && atomic_load(&enabled) && atomic_load(&readers)
        && now < atomic_load(&expires) && t && now >= t && now - t <= 125 * millisecond;
}

static void changed(void) {
    dispatch_async(events, ^{
        AudioObjectPropertyAddress a[] = {
            { kAudioPlugInPropertyDeviceList, Global, 0 },
            { kAudioObjectPropertyOwnedObjects, Global, 0 }
        };
        host->PropertiesChanged(host, Plugin, 2, a);
    });
}

static void clearVoice(void) {
    atomic_store(&lastRead, 0);
    atomic_fetch_add(&generation, 1);
    if (!atomic_flag_test_and_set_explicit(&busy, memory_order_acquire)) {
        memset(&voice, 0, sizeof voice);
        atomic_flag_clear_explicit(&busy, memory_order_release);
    }
}

// The lock protects control messages only. Audio callbacks never wait for it.
static void expireLease(void) {
    atomic_store(&expires, 0);
    atomic_store(&device, 0);
    atomic_store(&readers, 0);
    clearVoice();
    owner = 0;
    memset(nonce, 0, sizeof nonce);
    serial = 0;
    changed();
}

static void checkLease(uint32_t id) {
    pthread_mutex_lock(&state);
    if (id == atomic_load(&device)) {
        uint64_t now = mach_continuous_time(), deadline = atomic_load(&expires);
        if (now >= deadline) expireLease();
        else {
            int64_t ms = (int64_t)((deadline - now) / millisecond) + 1;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC), events, ^{
                checkLease(id);
            });
        }
    }
    pthread_mutex_unlock(&state);
}

static void enqueue(const Header *h, const uint8_t *buffer, uint64_t now) {
    if (!reading(now) || h->generation != atomic_load(&generation) ||
        now - h->sent > 100 * millisecond ||
        atomic_flag_test_and_set_explicit(&busy, memory_order_acquire)) return;
    if (h->generation != voice.generation || now - voice.received > 100 * millisecond) {
        memset(&voice, 0, sizeof voice);
        voice.generation = h->generation;
    }
    voice.received = now;
    uint32_t extra = voice.available + h->count;
    if (extra > Capacity) {
        voice.head = (voice.head + extra - Capacity) % Capacity;
        voice.available = Capacity - h->count;
    }
    for (uint32_t i = 0; i < h->count; ++i) {
        float x;
        memcpy(&x, buffer + i * sizeof(float), sizeof(float));
        voice.samples[(voice.head + voice.available++) % Capacity] =
            isfinite(x) ? fmaxf(-1.f, fminf(1.f, x)) : 0.f;
    }
    atomic_flag_clear_explicit(&busy, memory_order_release);
}

static OSStatus receive(pid_t pid, CFDataRef bytes) {
    if (!bytes || CFGetTypeID(bytes) != CFDataGetTypeID()) return Invalid;
    const uint8_t *data = CFDataGetBytePtr(bytes);
    CFIndex n = CFDataGetLength(bytes);
    Header h;
    if (!data || n < (CFIndex)sizeof h) return Invalid;
    memcpy(&h, data, sizeof h);
    if (h.version != Protocol || h.action < Open || h.action > Samples || !h.sequence ||
        h.count > Packet || (h.action == Samples) != (h.count > 0) ||
        n != (CFIndex)(sizeof h + h.count * sizeof(float))) return Invalid;
    if (pid < 2 || (h.action == Open && !authorized(pid))) return Denied;
    OSStatus result = Denied;
    pthread_mutex_lock(&state);
    uint64_t now = mach_continuous_time();
    if (owner && now >= atomic_load(&expires)) expireLease();
    if (h.sent > now || now - h.sent > 600 * millisecond) goto done;
    if (h.action == Open) {
        if (owner || h.sequence != 1 || !memcmp(h.nonce, (uint8_t[16]){0}, 16)) goto done;
        owner = pid;
        memcpy(nonce, h.nonce, 16);
        serial = h.sequence;
        atomic_store(&enabled, true);
        atomic_store(&anchor, mach_absolute_time());
        atomic_store(&expires, now + 950 * millisecond);
        uint32_t id = nextID;
        nextID += 2;
        if (nextID < 16) nextID = 16;
        atomic_store(&device, id);
        changed();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 950 * NSEC_PER_MSEC), events, ^{
            checkLease(id);
        });
    } else {
        if (owner != pid || memcmp(h.nonce, nonce, 16) || h.sequence <= serial) goto done;
        serial = h.sequence;
        if (h.action == Renew) atomic_store(&expires, now + 950 * millisecond);
        if (h.action == Close) expireLease();
        if (h.action == Samples) enqueue(&h, data + sizeof h, now);
    }
    result = noErr;
done:
    pthread_mutex_unlock(&state);
    return result;
}

typedef AudioServerPlugInDriverRef Driver;
typedef AudioObjectPropertyAddress Address;
typedef const AudioServerPlugInIOCycleInfo *Cycle;
static const AudioStreamBasicDescription format = {
    .mSampleRate = Rate, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
    .mChannelsPerFrame = 1, .mBitsPerChannel = 32
};

// Size and value are produced by the same switch, including the zero-device state.
// Custom property reads expose only demand, never the nonce or sample data.
static OSStatus property(UInt32 object, const Address *a, UInt32 qualifierSize, const void *qualifier,
                         UInt32 capacity, UInt32 *length, void *out) {
    if (!a || !length || a->mElement != 0) return Unknown;
    UInt32 current = atomic_load(&device);
    bool plugin = object == Plugin, mic = current && object == current;
    bool stream = current && object == current + 1;
    if (!plugin && !mic && !stream) return kAudioHardwareBadObjectError;
    bool input = a->mScope == Input, output = a->mScope == Output;
    if (a->mScope != Global && (!mic || (!input && !output))) return Unknown;
    UInt32 prop = a->mSelector;
    #define PUT(src,len) do { UInt32 want = (UInt32)(len); \
        if (out && capacity < want) return Invalid; \
        if (out && want) memcpy(out, (src), want); *length = want; return noErr; } while (0)
    #define U(v) do { UInt32 value = (v); PUT(&value, sizeof value); } while (0)
    #define Str(v) do { CFStringRef str = (v); PUT(&str, sizeof str); } while (0)
    #define Opt(v,has) do { UInt32 value = (v); PUT(&value, (has) ? sizeof value : 0); } while (0)
    if (prop == kAudioObjectPropertyBaseClass) U(kAudioObjectClassID);
    if (prop == kAudioObjectPropertyClass)
        U(plugin ? kAudioPlugInClassID : mic ? kAudioDeviceClassID : kAudioStreamClassID);
    if (prop == kAudioObjectPropertyOwner) U(plugin ? kAudioObjectUnknown : mic ? Plugin : current);
    if (prop == kAudioObjectPropertyName) Str(plugin ? Vendor : Name);
    if (prop == kAudioObjectPropertyManufacturer) Str(Vendor);
    if (prop == kAudioObjectPropertyOwnedObjects)
        Opt(plugin ? current : current + 1, (plugin && current) || (mic && !output));
    if (plugin) {
        switch (prop) {
        case kAudioObjectPropertyCustomPropertyInfoList: {
            const AudioServerPlugInCustomPropertyInfo info = {
                Command, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                kAudioServerPlugInCustomPropertyDataTypeNone
            };
            PUT(&info, sizeof info);
        }
        case Command: {
            if (out && capacity < sizeof(CFDataRef)) return Invalid;
            CFDataRef response = NULL;
            if (out) {
                const uint32_t status[4] = { Protocol, current, reading(mach_continuous_time()),
                                             atomic_load(&generation) };
                response = CFDataCreate(NULL, (const UInt8 *)status, sizeof status);
                if (!response) return kAudioHardwareUnspecifiedError;
            }
            PUT(&response, sizeof response);
        }
        case kAudioPlugInPropertyBundleID: Str(DriverID);
        case kAudioPlugInPropertyResourceBundle: Str(CFSTR(""));
        case kAudioPlugInPropertyDeviceList: Opt(current, current);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            CFStringRef uid = NULL;
            if (qualifier && qualifierSize == sizeof uid) memcpy(&uid, qualifier, sizeof uid);
            U(uid && CFEqual(uid, DeviceUID) ? current : 0);
        }
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList: Opt(0, false);
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice: U(0);
        default: return Unknown;
        }
    }
    if (mic) {
        switch (prop) {
        case kAudioDevicePropertyDeviceUID: Str(DeviceUID);
        case kAudioDevicePropertyModelUID: Str(DriverID);
        case kAudioDevicePropertyTransportType: U(kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: U(current);
        case kAudioDevicePropertyDeviceIsAlive: U(1);
        case kAudioDevicePropertyDeviceIsRunning: U(atomic_load(&readers) != 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: U(input ? 1 : 0);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyWantsControlsRestored:
        case kAudioDevicePropertyWantsStreamFormatsRestored: U(0);
        case kAudioDevicePropertyZeroTimeStampPeriod: U(Period);
        case kAudioDevicePropertyClockAlgorithm: U(kAudioDeviceClockAlgorithmRaw);
        case kAudioDevicePropertyClockIsStable: U(1);
        case kAudioDevicePropertyStreams: Opt(current + 1, !output);
        case kAudioObjectPropertyControlList: Opt(0, false);
        case kAudioDevicePropertyNominalSampleRate: {
            double rate = Rate;
            PUT(&rate, sizeof rate);
        }
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange range = { Rate, Rate };
            PUT(&range, sizeof range);
        }
        default: return Unknown;
        }
    }
    switch (prop) {
    case kAudioStreamPropertyIsActive: U(atomic_load(&enabled));
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyStartingChannel: U(1);
    case kAudioStreamPropertyTerminalType: U(kAudioStreamTerminalTypeMicrophone);
    case kAudioStreamPropertyLatency: U(0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: PUT(&format, sizeof format);
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
        AudioStreamRangedDescription f = { format, { Rate, Rate } };
        PUT(&f, sizeof f);
    }
    default: return Unknown;
    }
    #undef Str
    #undef PUT
    #undef Opt
    #undef U
}
static Boolean has(Driver d, UInt32 obj, pid_t p, const Address *a) {
    UInt32 len;
    return !property(obj,a,0,NULL,0,&len,NULL);
}
static OSStatus settable(Driver d, UInt32 obj, pid_t p, const Address *a, Boolean *can) {
    if (!can || !has(d,obj,p,a)) return Unknown;
    *can = a->mSelector == Command || a->mSelector == kAudioStreamPropertyIsActive;
    return noErr;
}
static OSStatus sizeOf(Driver d, UInt32 obj, pid_t p, const Address *a, UInt32 qs,
                       const void *q, UInt32 *len) {
    return property(obj,a,qs,q,0,len,NULL);
}
static OSStatus get(Driver d, UInt32 obj, pid_t p, const Address *a, UInt32 qs,
                    const void *q, UInt32 max, UInt32 *len, void *out) {
    if (!out && max) return Invalid;
    return property(obj,a,qs,q,max,len,out);
}
static OSStatus set(Driver d, UInt32 obj, pid_t p, const Address *a, UInt32 qs,
                    const void *q, UInt32 n, const void *data) {
    if (!a || !data || a->mElement || a->mScope != Global) return Unknown;
    if (obj == Plugin && a->mSelector == Command) {
        if (n != sizeof(CFDataRef)) return Invalid;
        CFDataRef blob;
        memcpy(&blob, data, sizeof blob);
        return receive(p, blob);
    }
    if (a->mSelector == kAudioStreamPropertyIsActive && n == sizeof(UInt32)) {
        UInt32 on;
        memcpy(&on, data, sizeof on);
        pthread_mutex_lock(&state);
        UInt32 current = atomic_load(&device);
        bool valid = current && obj == current + 1;
        if (valid && atomic_exchange(&enabled, on != 0) != (on != 0)) {
            clearVoice();
            dispatch_async(events, ^{
                if (atomic_load(&device) == current) {
                    Address prop = { kAudioStreamPropertyIsActive, Global, 0 };
                    host->PropertiesChanged(host, obj, 1, &prop);
                }
            });
        }
        pthread_mutex_unlock(&state);
        return valid ? noErr : kAudioHardwareBadObjectError;
    }
    return Unknown;
}

static OSStatus start(Driver d, UInt32 id, UInt32 client) {
    pthread_mutex_lock(&state);
    if (!id || id != atomic_load(&device) || mach_continuous_time() >= atomic_load(&expires)) {
        pthread_mutex_unlock(&state);
        return kAudioHardwareNotRunningError;
    }
    if (!atomic_load(&readers)) {
        clearVoice();
        atomic_store(&anchor, mach_absolute_time());
    }
    atomic_fetch_add(&readers, 1);
    pthread_mutex_unlock(&state);
    return noErr;
}
static OSStatus stop(Driver d, UInt32 id, UInt32 client) {
    pthread_mutex_lock(&state);
    if (id && id == atomic_load(&device) && atomic_load(&readers)
        && atomic_fetch_sub(&readers, 1) == 1) clearVoice();
    pthread_mutex_unlock(&state);
    return noErr;
}
static OSStatus timestamp(Driver d, UInt32 id, UInt32 client, Float64 *sample, UInt64 *time,
                          UInt64 *seed) CA_REALTIME_API {
    if (!id || id != atomic_load(&device)) return kAudioHardwareBadDeviceError;
    uint64_t base = atomic_load(&anchor), now = mach_absolute_time();
    uint64_t periods = now <= base ? 0 : (uint64_t)((now - base) / (ticksPerFrame * Period));
    *sample = (double)periods * Period;
    *time = base + (uint64_t)(*sample * ticksPerFrame);
    *seed = 1;
    return noErr;
}
static OSStatus will(Driver d, UInt32 id, UInt32 client, UInt32 kind, Boolean *perform, Boolean *inPlace) {
    *perform = kind == kAudioServerPlugInIOOperationReadInput;
    *inPlace = true;
    return noErr;
}
static OSStatus boundary(Driver d, UInt32 id, UInt32 client, UInt32 kind, UInt32 frames,
                         Cycle info) CA_REALTIME_API { return noErr; }

static OSStatus io(Driver d, UInt32 id, UInt32 stream, UInt32 client, UInt32 kind, UInt32 frames,
                   Cycle info, void *dest, void *other) CA_REALTIME_API {
    if (kind != kAudioServerPlugInIOOperationReadInput || !dest || !frames) return noErr;
    float *target = dest;
    memset(target, 0, sizeof(float) * frames);
    uint64_t now = mach_continuous_time();
    if (!id || stream != id + 1 || id != atomic_load(&device) ||
        !atomic_load(&readers) || !atomic_load(&enabled) || now >= atomic_load(&expires)) return noErr;
    atomic_store(&lastRead, now);
    if (atomic_flag_test_and_set_explicit(&busy, memory_order_acquire)) return noErr;
    if (voice.generation != atomic_load(&generation) || now - voice.received > 100 * millisecond) {
        if (voice.received) memset(&voice, 0, sizeof voice);
    } else if (voice.primed || voice.available >= Packet) {
        UInt32 take = frames < voice.available ? frames : voice.available;
        for (UInt32 i = 0; i < take; ++i) {
            target[i] = voice.samples[voice.head];
            voice.samples[voice.head] = 0;
            voice.head = (voice.head + 1) % Capacity;
        }
        voice.available -= take;
        voice.primed = take == frames;
    }
    if (id != atomic_load(&device) || voice.generation != atomic_load(&generation)) {
        memset(target, 0, sizeof(float) * frames);
        memset(&voice, 0, sizeof voice);
    }
    atomic_flag_clear_explicit(&busy, memory_order_release);
    return noErr;
}

static AudioServerPlugInDriverInterface table;
static AudioServerPlugInDriverInterface *instance = &table;
static _Atomic UInt32 refs;
static ULONG add(void *self) { return atomic_fetch_add(&refs, 1) + 1; }
static ULONG release(void *self) {
    UInt32 count = atomic_load(&refs);
    while (count && !atomic_compare_exchange_weak(&refs,&count,count - 1)) {}
    return count ? count - 1 : 0;
}
static HRESULT query(void *self, REFIID uuid, LPVOID *out) {
    if (!out) return E_POINTER;
    *out = NULL;
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    bool matches = CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(req);
    if (!matches) return E_NOINTERFACE;
    add(self);
    *out = &instance;
    return S_OK;
}
static OSStatus initialize(Driver d, AudioServerPlugInHostRef h) {
    if (!h) return Illegal;
    mach_timebase_info_data_t base;
    if (mach_timebase_info(&base) != KERN_SUCCESS || !base.numer || !base.denom) return Illegal;
    millisecond = 1000000ull * base.denom / base.numer;
    ticksPerFrame = 1e9 * base.denom / base.numer / Rate;
    events = dispatch_queue_create("org.blackremote.community.voice.control", DISPATCH_QUEUE_SERIAL);
    host = h;
    return noErr;
}
static OSStatus create(Driver d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *client,
                       UInt32 *id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus destroy(Driver d, UInt32 id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus attach(Driver d, UInt32 id, const AudioServerPlugInClientInfo *info) {
    return id && id == atomic_load(&device) ? noErr : kAudioHardwareBadDeviceError;
}
static OSStatus detach(Driver d, UInt32 id, const AudioServerPlugInClientInfo *info) { return noErr; }
static OSStatus configuration(Driver d, UInt32 id, UInt64 action, void *info) { return Illegal; }
static AudioServerPlugInDriverInterface table = {
    NULL, query, add, release, initialize, create, destroy, attach, detach, configuration,
    configuration, has, settable, sizeOf, get, set, start, stop, timestamp, will, boundary, io, boundary
};

__attribute__((visibility("default")))
void *BlackRemoteVoiceFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    add(NULL);
    return &instance;
}
