import Foundation
import CoreAudio

private final class Level: @unchecked Sendable {
    var calls = 0, nonzero = 0, overflow = 0
    func read(_ input: UnsafePointer<AudioBufferList>) {
        calls += 1
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        for b in list {
            guard b.mNumberChannels == 1, let data = b.mData else { continue }
            let values = data.assumingMemoryBound(to: Float.self)
            for idx in 0..<(Int(b.mDataByteSize)/4) {
                let x = values[idx]
                if !x.isFinite || abs(x)>1 { overflow += 1 }
                else if abs(x)>0.00005 { nonzero += 1 }
            }
        }
    }
}
private func address(_ key: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal)
    -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: key,mScope: scope,mElement: kAudioObjectPropertyElementMain)
}
private func property(_ id: UInt32,_ key: UInt32) -> UInt32? {
    var a=address(key), n: UInt32=4, v: UInt32=0
    return AudioObjectGetPropertyData(id,&a,0,nil,&n,&v)==noErr ? v:nil
}
private func readUID(_ id: UInt32)->String? {
    var a=address(kAudioDevicePropertyDeviceUID), ref:Unmanaged<CFString>?, n=UInt32(MemoryLayout<CFString>.size)
    guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&ref)==noErr else{return nil}
    return ref?.takeRetainedValue() as String?
}
@main private enum Meter {
    static func main(){
        let sys=AudioObjectID(kAudioObjectSystemObject)
        let args=CommandLine.arguments
        guard args.count==2, let ms=UInt32(args[1]), (250...6000).contains(ms),
              let id=property(sys,kAudioHardwarePropertyDefaultInputDevice),
              property(id,kAudioDevicePropertyTransportType)==kAudioDeviceTransportTypeVirtual,
              readUID(id)=="org.blackremote.community.voice.input" else{print("inactive");exit(2)}
        let level=Level()
        var io:AudioDeviceIOProcID?
        let q=DispatchQueue(label:"voice.level")
        let st=AudioDeviceCreateIOProcIDWithBlock(&io,id,q){_,input,_,_,_ in level.read(input)}
        guard st==0, let io else{print("meter",st);exit(3)}
        guard readUID(id)=="org.blackremote.community.voice.input" else{
            _=AudioDeviceDestroyIOProcID(id,io);exit(4)
        }
        let start=AudioDeviceStart(id,io)
        if start==noErr {usleep(ms*1000);_=AudioDeviceStop(id,io)}
        _=AudioDeviceDestroyIOProcID(id,io)
        q.sync{print("meter",start,"calls",level.calls,"signal",level.nonzero,"clipped",level.overflow)}
    }
}
