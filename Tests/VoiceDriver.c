// Exercise the actual plug-in entry points in a private in-process host.
// No HAL device is created. No audio hardware is opened.
#include "../Sources/Voice/BridgeDriver.c"
#include <assert.h>
#include <stdio.h>
#include <unistd.h>
static _Atomic unsigned changes;
static OSStatus notification(AudioServerPlugInHostRef h, UInt32 obj, UInt32 n, const Address *props) {
    assert(h && obj == Plugin && n == 2 && props[0].mSelector == kAudioPlugInPropertyDeviceList);
    atomic_fetch_add(&changes,1);
    return noErr;
}
static OSStatus submit(Driver d, pid_t client, Header *h, float *pcm) {
    CFMutableDataRef b = CFDataCreateMutable(NULL,0);
    CFDataAppendBytes(b,(UInt8 *)h,sizeof(*h));
    if (pcm) CFDataAppendBytes(b,(UInt8 *)pcm,h->count * sizeof(float));
    Address a = { Command,Global,0 };
    OSStatus status = (*d)->SetPropertyData(d,Plugin,client,&a,0,NULL,sizeof b,&b);
    CFRelease(b);
    return status;
}
static unsigned listCount(Driver d, UInt32 obj, UInt32 selector, UInt32 scope) {
    Address a = { selector,scope,0 };
    UInt32 n = UINT32_MAX;
    assert((*d)->GetPropertyDataSize(d,obj,getpid(),&a,0,NULL,&n)==noErr);
    return n / sizeof(UInt32);
}
static UInt32 number(Driver d, UInt32 obj, UInt32 selector, UInt32 scope) {
    Address a = { selector,scope,0 };
    UInt32 value = UINT32_MAX, size = 0;
    assert((*d)->GetPropertyData(d,obj,getpid(),&a,0,NULL,sizeof value,&size,&value)==noErr);
    assert(size==sizeof value);
    return value;
}
int main(void) {
    AudioServerPlugInHostInterface mock = { .PropertiesChanged=notification };
    assert(!BlackRemoteVoiceFactory(NULL,IUnknownUUID));
    Driver d=BlackRemoteVoiceFactory(NULL,kAudioServerPlugInTypeUUID);
    assert(d && (*d)->Initialize(d,&mock)==noErr);
    assert(!listCount(d,Plugin,kAudioPlugInPropertyDeviceList,Global));
    Header h={.version=Protocol,.action=Open,.sequence=1,.sent=mach_continuous_time()};
    arc4random_buf(h.nonce,sizeof h.nonce);
    assert(submit(d,0,&h,NULL)==Denied);
    assert(submit(d,getppid(),&h,NULL)==Denied);
    assert(authorized(getpid()));
    assert(submit(d,getpid(),&h,NULL)==noErr);
    assert(submit(d,getpid(),&h,NULL)==Denied);
    assert(listCount(d,Plugin,kAudioPlugInPropertyDeviceList,Global)==1);
    UInt32 mic=number(d,Plugin,kAudioPlugInPropertyDeviceList,Global);
    assert(mic && listCount(d,mic,kAudioDevicePropertyStreams,Input)==1);
    assert(!listCount(d,mic,kAudioDevicePropertyStreams,Output));
    assert(number(d,mic,kAudioDevicePropertyDeviceCanBeDefaultDevice,Input)==1);
    assert(number(d,mic,kAudioDevicePropertyDeviceCanBeDefaultDevice,Output)==0);
    assert(!reading(mach_continuous_time()));
    assert((*d)->StartIO(d,mic,5)==noErr);
    assert(!reading(mach_continuous_time()));
    float f[Packet];
    AudioServerPlugInIOCycleInfo cycle={0};
    assert((*d)->DoIOOperation(d,mic,mic+1,5,kAudioServerPlugInIOOperationReadInput,
                               Packet,&cycle,f,NULL)==noErr);
    assert(reading(mach_continuous_time()));
    for(unsigned i=0;i<Packet;i++) assert(f[i]==0);
    h.sequence++;
    h.generation=atomic_load(&generation);
    h.sent=mach_continuous_time();
    h.action=Samples;h.count=Packet;
    for(unsigned i=0;i<Packet;i++) f[i]=i%2==0 ? 0.15f : -0.15f;
    f[0]=NAN; f[1]=-2.f;
    assert(submit(d,getpid(),&h,NULL)==Invalid);
    h.nonce[0]^=1;
    assert(submit(d,getpid(),&h,f)==Denied);
    h.nonce[0]^=1;
    assert(submit(d,getpid(),&h,f)==noErr);
    assert(submit(d,getpid(),&h,f)==Denied);
    memset(f,0,sizeof f);
    assert((*d)->DoIOOperation(d,mic,mic+1,5,kAudioServerPlugInIOOperationReadInput,
                               Packet,&cycle,f,NULL)==noErr);
    assert(f[0]==0 && f[1]==-1.f && f[2]==0.15f && f[Packet-1]==-0.15f);
    h.sequence++;
    assert(submit(d,getpid(),&h,f)==noErr);
    assert((*d)->StopIO(d,mic,5)==noErr);
    assert(!reading(mach_continuous_time()));
    assert((*d)->StartIO(d,mic,5)==noErr);
    assert((*d)->DoIOOperation(d,mic,mic+1,5,kAudioServerPlugInIOOperationReadInput,
                               Packet,&cycle,f,NULL)==noErr);
    for(unsigned i=0;i<Packet;i++) assert(f[i]==0);
    h.action=Renew; h.count=0; ++h.sequence; h.sent=mach_continuous_time();
    assert(submit(d,getpid(),&h,NULL)==noErr);
    h.action=Close; h.sequence++;
    assert(submit(d,getpid(),&h,NULL)==noErr);
    assert(!listCount(d,Plugin,kAudioPlugInPropertyDeviceList,Global));
    assert(!reading(mach_continuous_time()));
    h.action=Open; h.sequence=1; h.sent=mach_continuous_time();
    arc4random_buf(h.nonce,sizeof h.nonce);
    assert(submit(d,getpid(),&h,NULL)==noErr);
    assert((*d)->StartIO(d,mic,6)!=noErr);
    usleep(1150000);
    assert(!listCount(d,Plugin,kAudioPlugInPropertyDeviceList,Global));
    assert(atomic_load(&changes)==4);
    puts("Voice driver pass: signature, visibility, default, request, PCM, reset, replay, expiry");
    return 0;
}
