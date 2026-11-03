#ifndef CBROTHERICA_H
#define CBROTHERICA_H

#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>

/// Runs the Image Capture device module. Never returns.
int brica_main(int argc, const char *argv[]);

/// Appends a line to ~/Library/Logs/BrotherICA.log.
void brica_log(const char *message);

/// Tells clients that a page is finished. `documentPath` is the file it went to, or NULL for memory transfers.
void brica_page_done(const char *documentPath);

/// Tells clients that the scan is over. `error` is 0 unless it failed.
void brica_scan_done(int32_t error);

/// Tells clients that the scan was cancelled.
void brica_scan_cancelled(void);

/// Tells clients whether there is paper in the feeder.
void brica_feeder_changed(bool loaded);

/// Shows a message about a device problem.
void brica_device_error(const char *message);

/// Asks clients whether to go on. Returns their reply, anything but 0 means stop.
uint32_t brica_progress(void);

/// Sends one band of image data to clients. Returns their reply, anything but 0 means stop.
uint32_t brica_send_band(uint32_t width, uint32_t height, uint32_t bitsPerPixel, uint32_t bitsPerComponent,
                         uint32_t components, uint32_t pixelType, uint32_t bytesPerRow, uint32_t startRow,
                         uint32_t rows, uint32_t size, void *data);

// Implemented in Swift.
extern void brswift_open_device(uint32_t locationID);
extern void brswift_close_device(void);
extern CFMutableDictionaryRef brswift_copy_parameters(void);
extern void brswift_set_parameters(CFDictionaryRef parameters);
extern int32_t brswift_start_scan(void);
extern int32_t brswift_scan_result(void);
extern void brswift_cancel_scan(void);
extern void brswift_watch_feeder(bool enabled);

#endif
