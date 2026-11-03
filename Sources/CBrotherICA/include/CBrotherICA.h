#ifndef CBROTHERICA_H
#define CBROTHERICA_H

#include <CoreFoundation/CoreFoundation.h>

/// Runs the Image Capture device module. Never returns.
int brica_main(int argc, const char *argv[]);

/// Appends a line to ~/Library/Logs/BrotherICA.log.
void brica_log(const char *message);

/// Sends a notification about the scanner object, with an optional subtype and document name.
void brica_notify(const char *type, const char *subtype, const char *documentName);

/// Tells clients about one band of image data.
void brica_send_band(uint32_t width, uint32_t height, uint32_t bitsPerPixel, uint32_t bitsPerComponent,
                     uint32_t components, uint32_t bytesPerRow, uint32_t startRow, uint32_t rows,
                     uint32_t size, void *data);

// Implemented in Swift.
extern void brswift_open_device(uint32_t locationID);
extern void brswift_close_device(void);
extern CFMutableDictionaryRef brswift_copy_parameters(void);
extern void brswift_set_parameters(CFDictionaryRef parameters);
extern int32_t brswift_start_scan(void);
extern int32_t brswift_document_loaded(void);

#endif
