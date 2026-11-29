# SPDX-License-Identifier: GPL-2.0
hostprogs-y	:= mdp
# Kernel headers go *after* the host libc's own: bionic's libc headers include
# <linux/*.h> themselves and break if they pick up this tree's copies first.
# Only capability.h is forced to this kernel's version (see compat/).
HOST_EXTRACFLAGS += \
	-I$(srctree)/scripts/selinux/compat \
	-idirafter $(srctree)/include/uapi -idirafter $(srctree)/include \
	-idirafter $(srctree)/security/selinux/include

always		:= $(hostprogs-y)
clean-files	:= policy.* file_contexts
