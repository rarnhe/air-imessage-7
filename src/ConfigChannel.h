#include "Manifest.h"
#include <sys/time.h>
#include <stdlib.h>
#include <stdio.h>
#pragma once
#import <Foundation/Foundation.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <errno.h>
#include <arpa/inet.h>

#define CONFIG_SOCKET APP_RUNTIME_DIR "/config.sock"
#define MAX_FRAME (256 * 1024)

static inline void SetTimeoutsSeconds(int fd, int seconds) {
    if (fd < 0) return;
    int clamped = seconds > 0 ? seconds : 3;
    struct timeval timeout = { clamped, 0 };
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

static inline void SetTimeouts(int fd) {
    SetTimeoutsSeconds(fd, 3);
}

static inline BOOL TransferBytes(int fd, void *buf, size_t size, BOOL sendBytes) {
    char *p = buf;
    while (size) {
        ssize_t n = sendBytes ? write(fd, p, size) : read(fd, p, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        p += n;
        size -= n;
    }
    return YES;
}

static inline BOOL SendFrame(int fd, NSData *data) {
    if (!data.length || data.length > MAX_FRAME) return NO;
    uint32_t length = htonl((uint32_t)data.length);
    return TransferBytes(fd, &length, sizeof(length), YES) &&
           TransferBytes(fd, (void *)data.bytes, data.length, YES);
}

static inline NSData *ReadFrame(int fd) {
    uint32_t length = 0;
    if (!TransferBytes(fd, &length, sizeof(length), NO)) return nil;
    length = ntohl(length);
    if (!length || length > MAX_FRAME) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:length];
    return TransferBytes(fd, data.mutableBytes, length, NO) ? data : nil;
}
