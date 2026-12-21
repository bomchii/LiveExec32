#import <CoreMIDI/CoreMIDI.h>

#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#pragma clang diagnostic ignored "-Wnonnull"

MIDIPacket *MIDIPacketListInit(MIDIPacketList *packetList) {
    if(!packetList) return NULL;
    packetList->numPackets = 0;
    packetList->packet[0].timeStamp = 0;
    packetList->packet[0].length = 0;
    return &packetList->packet[0];
}

MIDIPacket *MIDIPacketListAdd(MIDIPacketList *packetList,
                              ByteCount listSize,
                              MIDIPacket *currentPacket,
                              MIDITimeStamp time,
                              ByteCount dataLength,
                              const Byte *data) {
    if(!packetList || !currentPacket || (dataLength && !data) ||
       dataLength > UINT16_MAX) {
        return NULL;
    }

    const uintptr_t listStart = (uintptr_t)packetList;
    if(listSize < offsetof(MIDIPacketList, packet) ||
       listStart > UINTPTR_MAX - listSize) {
        return NULL;
    }
    const uintptr_t listEnd = listStart + listSize;
    const uintptr_t firstPacket = (uintptr_t)&packetList->packet[0];
    const uintptr_t current = (uintptr_t)currentPacket;
    if(current < firstPacket || current >= listEnd) return NULL;

    MIDIPacket *newPacket;
    if(packetList->numPackets == 0) {
        if(currentPacket != &packetList->packet[0]) return NULL;
        newPacket = currentPacket;
    } else {
        if(current > UINTPTR_MAX - offsetof(MIDIPacket, data) -
               currentPacket->length) {
            return NULL;
        }
        newPacket = MIDIPacketNext(currentPacket);
    }

    const uintptr_t packetStart = (uintptr_t)newPacket;
    const size_t unalignedSize = offsetof(MIDIPacket, data) + dataLength;
    if(unalignedSize > SIZE_MAX - 3) return NULL;
    const size_t packetSize = (unalignedSize + 3) & ~(size_t)3;
    if(packetStart < firstPacket || packetStart > listEnd ||
       packetSize > listEnd - packetStart ||
       packetList->numPackets == UINT32_MAX) {
        return NULL;
    }

    newPacket->timeStamp = time;
    newPacket->length = (UInt16)dataLength;
    if(dataLength) memcpy(newPacket->data, data, dataLength);
    packetList->numPackets++;
    return newPacket;
}

void MIDIThruConnectionParamsInitialize(
        MIDIThruConnectionParams *parameters) {
    if(!parameters) return;
    memset(parameters, 0, sizeof(*parameters));
    for(UInt8 channel = 0; channel < 16; channel++)
        parameters->channelMap[channel] = channel;
    parameters->highNote = 127;
}

static uint32_t LC32MIDINextObjectToken = 1;

static MIDIObjectRef LC32MIDIAllocateToken(void) {
    return (MIDIObjectRef)__sync_fetch_and_add(&LC32MIDINextObjectToken, 1u);
}

OSStatus MIDIClientCreate(CFStringRef name,
                          MIDINotifyProc notifyProc,
                          void *notifyRefCon,
                          MIDIClientRef *outClient) {
    (void)name;
    (void)notifyProc;
    (void)notifyRefCon;
    if(!outClient) return kMIDIInvalidClient;
    *outClient = (MIDIClientRef)LC32MIDIAllocateToken();
    return noErr;
}

OSStatus MIDIClientDispose(MIDIClientRef client) {
    return client ? noErr : kMIDIInvalidClient;
}

OSStatus MIDIInputPortCreate(MIDIClientRef client,
                             CFStringRef portName,
                             MIDIReadProc readProc,
                             void *refCon,
                             MIDIPortRef *outPort) {
    (void)portName;
    (void)readProc;
    (void)refCon;
    if(!client) return kMIDIInvalidClient;
    if(!outPort) return kMIDIInvalidPort;
    *outPort = (MIDIPortRef)LC32MIDIAllocateToken();
    return noErr;
}

OSStatus MIDIOutputPortCreate(MIDIClientRef client,
                              CFStringRef portName,
                              MIDIPortRef *outPort) {
    (void)portName;
    if(!client) return kMIDIInvalidClient;
    if(!outPort) return kMIDIInvalidPort;
    *outPort = (MIDIPortRef)LC32MIDIAllocateToken();
    return noErr;
}

OSStatus MIDIPortDispose(MIDIPortRef port) {
    return port ? noErr : kMIDIInvalidPort;
}

OSStatus MIDIPortConnectSource(MIDIPortRef port,
                               MIDIEndpointRef source,
                               void *connRefCon) {
    (void)connRefCon;
    if(!port) return kMIDIInvalidPort;
    if(!source) return kMIDIInvalidEndpoint;
    return noErr;
}

OSStatus MIDIPortDisconnectSource(MIDIPortRef port,
                                  MIDIEndpointRef source) {
    if(!port) return kMIDIInvalidPort;
    if(!source) return kMIDIInvalidEndpoint;
    return noErr;
}

OSStatus MIDISend(MIDIPortRef port,
                  MIDIEndpointRef dest,
                  const MIDIPacketList *pktlist) {
    (void)pktlist;
    if(!port) return kMIDIInvalidPort;
    if(!dest) return kMIDIInvalidEndpoint;
    return noErr;
}

OSStatus MIDISourceCreate(MIDIClientRef client,
                          CFStringRef name,
                          MIDIEndpointRef *outSrc) {
    (void)name;
    if(!client) return kMIDIInvalidClient;
    if(!outSrc) return kMIDIInvalidEndpoint;
    *outSrc = (MIDIEndpointRef)LC32MIDIAllocateToken();
    return noErr;
}

OSStatus MIDIDestinationCreate(MIDIClientRef client,
                               CFStringRef name,
                               MIDIReadProc readProc,
                               void *refCon,
                               MIDIEndpointRef *outDest) {
    (void)name;
    (void)readProc;
    (void)refCon;
    if(!client) return kMIDIInvalidClient;
    if(!outDest) return kMIDIInvalidEndpoint;
    *outDest = (MIDIEndpointRef)LC32MIDIAllocateToken();
    return noErr;
}

OSStatus MIDIEndpointDispose(MIDIEndpointRef endpt) {
    return endpt ? noErr : kMIDIInvalidEndpoint;
}

ItemCount MIDIGetNumberOfDevices(void) {
    return 0;
}

ItemCount MIDIGetNumberOfSources(void) {
    return 0;
}

ItemCount MIDIGetNumberOfDestinations(void) {
    return 0;
}

MIDIDeviceRef MIDIGetDevice(ItemCount deviceIndex0) {
    (void)deviceIndex0;
    return 0;
}

MIDIEndpointRef MIDIGetSource(ItemCount sourceIndex0) {
    (void)sourceIndex0;
    return 0;
}

MIDIEndpointRef MIDIGetDestination(ItemCount destIndex0) {
    (void)destIndex0;
    return 0;
}

OSStatus MIDIObjectGetStringProperty(MIDIObjectRef obj,
                                     CFStringRef propertyID,
                                     CFStringRef *str) {
    (void)obj;
    (void)propertyID;
    if(str) *str = NULL;
    return kMIDIUnknownProperty;
}

OSStatus MIDIObjectGetIntegerProperty(MIDIObjectRef obj,
                                      CFStringRef propertyID,
                                      SInt32 *outValue) {
    (void)obj;
    (void)propertyID;
    if(outValue) *outValue = 0;
    return kMIDIUnknownProperty;
}
