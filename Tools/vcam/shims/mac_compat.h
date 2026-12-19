/* macOS shims for building vcam's TCP backend. */
#pragma once
#include <netinet/tcp.h>
#ifndef TCP_QUICKACK
#define TCP_QUICKACK TCP_NODELAY
#endif
