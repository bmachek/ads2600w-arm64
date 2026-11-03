#import <Foundation/Foundation.h>
#import <ICADevices/ICADevices.h>
#include "CBrotherICA.h"

static ICAObject gDeviceObject = 0;
static ICAScannerSessionID gSession = 0;

void brica_log(const char *message) {
    static NSFileHandle *log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/BrotherICA.log"];
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        log = [NSFileHandle fileHandleForWritingAtPath:path];
    });
    NSString *line = [NSString stringWithFormat:@"%@ %s\n", [NSDate date], message];
    [log writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
}

#define LOGF(...) do { char _b[1024]; snprintf(_b, sizeof _b, __VA_ARGS__); brica_log(_b); } while (0)

static void logDictionary(const char *title, CFDictionaryRef dict) {
    NSString *text = [(__bridge NSDictionary *)dict description];
    LOGF("%s: %s", title, text.UTF8String);
}

void brica_notify(const char *type, const char *subtype, const char *documentName) {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[(NSString *)kICANotificationICAObjectKey] = @(gDeviceObject);
    dict[(NSString *)kICANotificationTypeKey] = @(type);
    if (subtype) dict[(NSString *)kICANotificationSubTypeKey] = @(subtype);
    if (documentName) dict[(NSString *)kICANotificationScannerDocumentNameKey] = @(documentName);
    ICASendNotificationPB pb;
    memset(&pb, 0, sizeof pb);
    pb.notificationDictionary = (__bridge CFMutableDictionaryRef)dict;
    ICAError err = ICDSendNotificationAndWaitForReply(&pb);
    LOGF("notify %s/%s -> err=%d reply=%u", type, subtype ?: "-", err, (unsigned)pb.replyCode);
}

void brica_send_band(uint32_t width, uint32_t height, uint32_t bitsPerPixel, uint32_t bitsPerComponent,
                     uint32_t components, uint32_t bytesPerRow, uint32_t startRow, uint32_t rows,
                     uint32_t size, void *data) {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[(NSString *)kICANotificationICAObjectKey] = @(gDeviceObject);
    dict[(NSString *)kICANotificationTypeKey] = (NSString *)kICANotificationTypeScanProgressStatus;
    dict[(NSString *)kICANotificationSubTypeKey] = (NSString *)kICANotificationSubTypeDocumentLoaded;
    ICAError err = ICDAddBandInfoToNotificationDictionary((__bridge CFMutableDictionaryRef)dict, width, height,
                                                          bitsPerPixel, bitsPerComponent, components,
                                                          0, 0, bytesPerRow, startRow,
                                                          rows, size, data);
    ICASendNotificationPB pb;
    memset(&pb, 0, sizeof pb);
    pb.notificationDictionary = (__bridge CFMutableDictionaryRef)dict;
    ICAError sent = ICDSendNotificationAndWaitForReply(&pb);
    if (err || sent) LOGF("band row %u: add=%d send=%d", startRow, err, sent);
}

static ICAError openUSB(UInt32 locationID, io_string_t path, ScannerObjectInfo *info) {
    LOGF("OpenUSB location=0x%08x path=%s", (unsigned)locationID, path ? path : "-");
    info->icaObjectInfo.objectType = kICADevice;
    info->icaObjectInfo.objectSubtype = kICADeviceScanner;
    info->uniqueID = locationID;
    strlcpy((char *)info->name, "Brother ADS-2600W", sizeof info->name);
    gDeviceObject = info->icaObject;
    brswift_open_device(locationID);
    return noErr;
}

static ICAError cbOpenUSBDevice(UInt32 locationID, ScannerObjectInfo *info) { return openUSB(locationID, NULL, info); }
static ICAError cbOpenUSBDeviceWithPath(UInt32 locationID, io_string_t path, ScannerObjectInfo *info) {
    return openUSB(locationID, path, info);
}

static ICAError cbCloseDevice(ScannerObjectInfo *info) {
    brica_log("CloseDevice");
    brswift_close_device();
    return noErr;
}

static ICAError cbPeriodicTask(ScannerObjectInfo *info) { return noErr; }

static ICAError cbGetObjectInfo(const ScannerObjectInfo *parent, UInt32 index, ScannerObjectInfo *info) {
    return kICAIndexOutOfRangeErr;
}

static ICAError cbCleanup(ScannerObjectInfo *info) {
    brica_log("Cleanup");
    return noErr;
}

static ICAError cbGetPropertyData(const ScannerObjectInfo *info, void *pb) {
    return ICDScannerGetStandardPropertyData(info, pb);
}

static ICAError cbSetPropertyData(const ScannerObjectInfo *info, const void *pb) { return paramErr; }

static ICAError cbSendMessage(const ScannerObjectInfo *info, ICD_ScannerObjectSendMessagePB *pb, ICDCompletion completion) {
    LOGF("SendMessage type=%u", (unsigned)pb->message.messageType);
    if (completion) completion((ICDHeader *)pb);
    return noErr;
}

static ICAError cbAddProperties(ScannerObjectInfo *info, CFMutableDictionaryRef dict) {
    brica_log("AddProperties");
    return noErr;
}

static ICAError cbOpenSession(const ScannerObjectInfo *info, ICD_ScannerOpenSessionPB *pb) {
    gSession = pb->sessionID;
    gDeviceObject = pb->object;
    LOGF("OpenSession %u", (unsigned)pb->sessionID);
    return noErr;
}

static ICAError cbCloseSession(const ScannerObjectInfo *info, ICD_ScannerCloseSessionPB *pb) {
    LOGF("CloseSession %u", (unsigned)pb->sessionID);
    gSession = 0;
    return noErr;
}

static ICAError cbInitialize(const ScannerObjectInfo *info, ICD_ScannerInitializePB *pb) {
    brica_log("Initialize");
    return noErr;
}

static ICAError cbGetParameters(const ScannerObjectInfo *info, ICD_ScannerGetParametersPB *pb) {
    logDictionary("GetParameters in", pb->theDict);
    CFMutableDictionaryRef params = brswift_copy_parameters();
    CFDictionaryApplyFunction(params, (CFDictionaryApplierFunction)CFDictionarySetValue, pb->theDict);
    CFRelease(params);
    return noErr;
}

static ICAError cbSetParameters(const ScannerObjectInfo *info, ICD_ScannerSetParametersPB *pb) {
    logDictionary("SetParameters", pb->theDict);
    brswift_set_parameters(pb->theDict);
    return noErr;
}

static ICAError cbStatus(const ScannerObjectInfo *info, ICD_ScannerStatusPB *pb) {
    pb->status = 0;
    return noErr;
}

static ICAError cbStart(const ScannerObjectInfo *info, ICD_ScannerStartPB *pb) {
    brica_log("Start");
    int32_t result = brswift_start_scan();
    LOGF("Start finished with %d", result);
    return result == 0 ? noErr : kICACommunicationErr;
}

int brica_main(int argc, const char *argv[]) {
    brica_log("Modul gestartet");
    gICDScannerCallbackFunctions.f_ICD_ScannerOpenUSBDevice = cbOpenUSBDevice;
    gICDScannerCallbackFunctions.f_ICD_ScannerOpenUSBDeviceWithIORegPath = cbOpenUSBDeviceWithPath;
    gICDScannerCallbackFunctions.f_ICD_ScannerCloseDevice = cbCloseDevice;
    gICDScannerCallbackFunctions.f_ICD_ScannerPeriodicTask = cbPeriodicTask;
    gICDScannerCallbackFunctions.f_ICD_ScannerGetObjectInfo = cbGetObjectInfo;
    gICDScannerCallbackFunctions.f_ICD_ScannerCleanup = cbCleanup;
    gICDScannerCallbackFunctions.f_ICD_ScannerGetPropertyData = cbGetPropertyData;
    gICDScannerCallbackFunctions.f_ICD_ScannerSetPropertyData = cbSetPropertyData;
    gICDScannerCallbackFunctions.f_ICD_ScannerSendMessage = cbSendMessage;
    gICDScannerCallbackFunctions.f_ICD_ScannerAddPropertiesToCFDictionary = cbAddProperties;
    gICDScannerCallbackFunctions.f_ICD_ScannerOpenSession = cbOpenSession;
    gICDScannerCallbackFunctions.f_ICD_ScannerCloseSession = cbCloseSession;
    gICDScannerCallbackFunctions.f_ICD_ScannerInitialize = cbInitialize;
    gICDScannerCallbackFunctions.f_ICD_ScannerGetParameters = cbGetParameters;
    gICDScannerCallbackFunctions.f_ICD_ScannerSetParameters = cbSetParameters;
    gICDScannerCallbackFunctions.f_ICD_ScannerStatus = cbStatus;
    gICDScannerCallbackFunctions.f_ICD_ScannerStart = cbStart;
    return ICD_ScannerMain(argc, argv);
}
