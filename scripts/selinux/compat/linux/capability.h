/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Host-tool shim: always use this kernel's capability definitions
 * (CAP_LAST_CAP decides which SELinux permissions get generated), even when
 * the host libc ships its own, different <linux/capability.h> (Android bionic).
 */
#ifndef __user
#define __user
#endif
#include "../../../../include/uapi/linux/capability.h"
