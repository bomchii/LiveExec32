#pragma once

#include <limits.h>

/*
 * Sandbox-compatible Darwin file-system syscall adapters.  Include
 * dynarmic_internal.h first for the guest integer aliases and Darwin types.
 */

int LC32CopyGuestCString(u32 guest_string, char output[PATH_MAX]);
int LC32GuestPathToHost(u32 guest_path, char output[PATH_MAX]);
int LC32ResolveGuestDirFdPath(int dirfd, u32 guest_path,
                              char host_path[PATH_MAX]);

int guest_link(u32 guest_source, u32 guest_destination);
int guest_chflags(u32 guest_path, u32 flags);
int guest_symlink(u32 guest_target, u32 guest_link_path);
int guest_mkfifo(u32 guest_path, mode_t mode);
int guest_rmdir(u32 guest_path);
int guest_utimes(u32 guest_path, u32 guest_times);
int guest_futimes(int fildes, u32 guest_times);
int guest_lchown(u32 guest_path, uid_t owner, gid_t group);
int guest_pathconf(u32 guest_path, int name);
int guest_truncate(u32 guest_path, off_t length);
int guest_shm_unlink(u32 guest_name);

ssize_t guest_getxattr(u32 guest_path, u32 guest_name,
                       u32 guest_value, size_t size,
                       u_int32_t position, int options);
ssize_t guest_fgetxattr(int fildes, u32 guest_name,
                        u32 guest_value, size_t size,
                        u_int32_t position, int options);
int guest_fsetxattr(int fildes, u32 guest_name,
                    u32 guest_value, size_t size,
                    u_int32_t position, int options);
int guest_removexattr(u32 guest_path, u32 guest_name, int options);
int guest_fremovexattr(int fildes, u32 guest_name, int options);
ssize_t guest_listxattr(u32 guest_path, u32 guest_name_buffer,
                        size_t size, int options);
ssize_t guest_flistxattr(int fildes, u32 guest_name_buffer,
                         size_t size, int options);

int guest_getgroups(int count, u32 guest_groups);
int guest_getlogin(u32 guest_name, u32 name_size);
int guest_poll(int syscall_number, u32 guest_descriptors,
               u32 descriptor_count, int timeout);
ssize_t guest_readv(int syscall_number, int fildes,
                    u32 guest_iov, int iov_count);
ssize_t guest_pwrite(int syscall_number, int fildes,
                     u32 guest_buffer, size_t byte_count,
                     off_t offset);

int guest_aio_read(u32 guest_control_block);
int guest_aio_write(u32 guest_control_block);
int guest_aio_suspend(u32 guest_list, int nent, u32 guest_timeout);
int guest_aio_cancel(int fildes, u32 guest_control_block);
int guest_aio_error(u32 guest_control_block);
int guest_aio_return(u32 guest_control_block);
void ClearGuestAioOperations();

int guest_openat(int syscall_number, int dirfd, u32 guest_path,
                 int oflag, int mode);
int guest_renameat(int fromfd, u32 guest_from, int tofd, u32 guest_to);
int guest_faccessat(int dirfd, u32 guest_path, int mode, int flag);
int guest_fchmodat(int dirfd, u32 guest_path, mode_t mode, int flag);
int guest_fchownat(int dirfd, u32 guest_path, uid_t owner, gid_t group,
                   int flag);
int guest_fstatat64(int dirfd, u32 guest_path, u32 guest_buffer, int flag);
int guest_linkat(int fromfd, u32 guest_from, int tofd, u32 guest_to, int flag);
int guest_unlinkat(int dirfd, u32 guest_path, int flag);
ssize_t guest_readlinkat(int dirfd, u32 guest_path, u32 guest_buffer,
                         size_t buffer_size);
int guest_symlinkat(u32 guest_target, int dirfd, u32 guest_link_path);
int guest_mkdirat(int dirfd, u32 guest_path, mode_t mode);
int guest_exchangedata(u32 guest_path1, u32 guest_path2,
                       unsigned int options);
