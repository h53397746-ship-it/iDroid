// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

static BOOL transferAll(int fd, void *buffer, size_t size, BOOL sending) {
  uint8_t *p = buffer;
  while (size) {
    ssize_t n = sending ? write(fd, p, size) : read(fd, p, size);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return NO;
    p += n;
    size -= n;
  }
  return YES;
}

// Single request/response over /dev/idroid-telephony (4-byte big-endian length + UTF-8 JSON).
NSDictionary *telephonyRequest(NSDictionary *payload, NSError **error) {
  NSError *__autoreleasing ignored = nil;
  if (!error) error = &ignored;
  int fd = open("/dev/idroid-telephony", O_RDWR | O_CLOEXEC);
  if (fd < 0) {
    *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{
      NSLocalizedDescriptionKey: @"Enable Phone, SMS & SIM bridge in Android iDroid Settings."
    }];
    return nil;
  }
  @try {
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
    struct timeval timeout = {15, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    NSData *req = [NSJSONSerialization dataWithJSONObject:payload options:0 error:error];
    if (!req) return nil;
    uint32_t len = htonl((uint32_t)req.length);
    if (!transferAll(fd, &len, 4, YES) ||
        !transferAll(fd, (void *)req.bytes, req.length, YES) ||
        !transferAll(fd, &len, 4, NO)) {
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EIO userInfo:@{
        NSLocalizedDescriptionKey: @"Lost connection to Android telephony bridge."
      }];
      return nil;
    }
    uint32_t respLen = ntohl(len);
    if (!respLen || respLen > (4 << 20)) {
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EMSGSIZE userInfo:nil];
      return nil;
    }
    NSMutableData *buf = [NSMutableData dataWithLength:respLen];
    if (!transferAll(fd, buf.mutableBytes, respLen, NO)) {
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EIO userInfo:nil];
      return nil;
    }
    id obj = [NSJSONSerialization JSONObjectWithData:buf options:0 error:error];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
  } @finally {
    close(fd);
  }
}
