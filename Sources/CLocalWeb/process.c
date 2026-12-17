#include "CLocalWeb.h"
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

static uint64_t process_start(const struct proc_bsdinfo *info) {
    return info->pbi_start_tvsec * 1000000ULL + info->pbi_start_tvusec;
}

int lw_identity(pid_t pid, uint64_t *start, char *path, uint32_t size) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
        info.pbi_status == SZOMB || info.pbi_uid != geteuid()) return 0;
    *start = process_start(&info);
    return proc_pidpath(pid, path, size) > 0;
}

static lw_process_state check_missing_process(pid_t pid) {
    return kill(pid, 0) == -1 && errno == ESRCH ? LW_PROCESS_STOPPED : LW_PROCESS_UNKNOWN;
}

lw_process_state lw_check_recorded_process(pid_t pid, uint64_t start, const char *executable) {
    if (pid <= 1) return LW_PROCESS_UNKNOWN;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info))
        return check_missing_process(pid);
    if (info.pbi_status == SZOMB || process_start(&info) != start) return LW_PROCESS_STOPPED;
    char path[LW_MAX_PROCESS_PATH] = {0};
    if (proc_pidpath(pid, path, sizeof(path)) <= 0 || memchr(path, '\0', sizeof(path)) == NULL)
        return check_missing_process(pid);
    if (strcmp(path, executable) != 0) return LW_PROCESS_STOPPED;
    return info.pbi_uid == geteuid() ? LW_PROCESS_RUNNING : LW_PROCESS_UNKNOWN;
}

static lw_process_state check_missing_supervisor(pid_t pid, uint64_t start) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    struct kinfo_proc info;
    size_t size = sizeof(info);
    if (sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size == sizeof(info) &&
        info.kp_proc.p_pid == pid && info.kp_proc.p_stat == SZOMB &&
        info.kp_eproc.e_ucred.cr_uid == geteuid()) {
        struct timeval time = info.kp_proc.p_starttime;
        if (time.tv_sec > 0 && time.tv_sec * 1000000ULL + time.tv_usec == start)
            return LW_PROCESS_STOPPED;
    }
    return check_missing_process(pid);
}

static const char *next_argument(const char *arg, const char *end) {
    const char *nul = memchr(arg, '\0', end - arg);
    return nul == NULL ? end : nul + 1;
}

enum argument_mode { exact_arguments, configuration_pair, master_title };

static int arguments_match_mode(pid_t pid, const char **expected, int count, enum argument_mode mode) {
    int maxargs;
    size_t size = sizeof(maxargs);
    int argmax[] = {CTL_KERN, KERN_ARGMAX};
    if (sysctl(argmax, 2, &maxargs, &size, NULL, 0) != 0 || maxargs <= (int)sizeof(int)) return 0;
    char *buffer = malloc(maxargs);
    if (buffer == NULL) return 0;
    size = maxargs;
    int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};
    int matches = 0;
    if (sysctl(mib, 3, buffer, &size, NULL, 0) == 0 && size > sizeof(int)) {
        int argc;
        memcpy(&argc, buffer, sizeof(argc));
        const char *end = buffer + size;
        // The kernel stores the exec path and NUL padding before argv[0].
        const char *arg = next_argument(buffer + sizeof(argc), end);
        while (arg < end && *arg == '\0') arg++;
        if (mode == master_title) {
            const char *next = next_argument(arg, end);
            matches = next > arg && next[-1] == '\0' && (size_t)(next - arg) == strlen(expected[0]) + 1 &&
                      memcmp(arg, expected[0], next - arg) == 0;
        }
        arg = next_argument(arg, end);
        for (int pos = 1; mode != master_title && arg < end && pos <= argc - count &&
             (mode != exact_arguments || argc == count + 1); pos++) {
            const char *candidate = arg;
            matches = 1;
            for (int i = 0; matches && i < count; i++) {
                const char *next = next_argument(candidate, end);
                matches = next > candidate && next[-1] == '\0' &&
                          (size_t)(next - candidate) == strlen(expected[i]) + 1 &&
                          memcmp(candidate, expected[i], next - candidate) == 0;
                candidate = next;
            }
            if (matches || mode == exact_arguments) break;
            arg = next_argument(arg, end);
        }
    }
    free(buffer);
    return matches;
}

static int arguments_match(pid_t pid, const char **expected, int count) {
    return arguments_match_mode(pid, expected, count, exact_arguments);
}

int lw_configuration_arguments_match(pid_t pid, const char *option, const char *path) {
    const char *expected[] = {option, path};
    return arguments_match_mode(pid, expected, 2, configuration_pair);
}

int lw_master_title_matches(pid_t pid, const char *title) {
    return arguments_match_mode(pid, &title, 1, master_title);
}

static int supervisor_arguments_match(pid_t pid, const char *home, const char *site, const char *mode) {
    const char *expected[] = {"--home", home, "redmine", "supervise", "--site", site, "--mode", mode};
    return arguments_match(pid, expected, 8);
}

int lw_database_arguments_match(pid_t pid, const char *defaults_argument) {
    return arguments_match(pid, &defaults_argument, 1);
}

int lw_process_has_open_file(pid_t pid, const char *path) {
    pid_t holders[64];
    int bytes = proc_listpidspath(PROC_UID_ONLY, geteuid(), path, PROC_LISTPIDSPATH_EXCLUDE_EVTONLY,
                                  holders, sizeof(holders));
    if (bytes > (int)sizeof(holders)) bytes = (int)sizeof(holders);
    for (int i = 0; i < bytes / (int)sizeof(pid_t); i++) {
        if (holders[i] == pid) return 1;
    }
    return 0;
}

int lw_database_file_unused(const char *path) {
    pid_t holder;
    return proc_listpidspath(PROC_UID_ONLY, geteuid(), path, PROC_LISTPIDSPATH_EXCLUDE_EVTONLY,
                             &holder, sizeof(holder)) == 0;
}

static int compare_inode(const void *a, const void *b) {
    ino_t left = *(const ino_t *)a, right = *(const ino_t *)b;
    return (left > right) - (left < right);
}

// Like proc_listpidspath, skip vanished descriptors and inaccessible processes.
// Other inspection errors must not count as evidence that a file is unused.
static int unavailable_reference(void) {
    return errno == ESRCH || errno == EBADF || errno == ENOENT || errno == EPERM || errno == EACCES;
}

// Match the regular-file cases of proc_listpidspath in one pass over the
// current user's processes. Directory references cannot match DB files.
static int database_files_open(pid_t pid, dev_t device, const ino_t *inodes, size_t count) {
    errno = 0;
    int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (size <= 0 && errno && !unavailable_reference()) return 1;
    while (size > 0) {
        if (size > INT_MAX / 2) return 1;
        size *= 2;
        struct proc_fdinfo *fds = malloc(size);
        if (!fds) return 1;
        errno = 0;
        int used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, size);
        if (used <= 0 && errno && !unavailable_reference()) {
            free(fds);
            return 1;
        }
        if (used >= size - (int)sizeof(*fds)) {
            free(fds);
            continue;
        }
        for (int i = 0; i < used / (int)sizeof(*fds); ++i) {
            if (fds[i].proc_fdtype != PROX_FDTYPE_VNODE) continue;
            struct vnode_fdinfo fd;
            int result = proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDVNODEINFO, &fd, sizeof(fd));
            if (result != sizeof(fd)) {
                if (result <= 0 && unavailable_reference()) continue;
                free(fds);
                return 1;
            }
            const struct vinfo_stat *file = &fd.pvi.vi_stat;
            if (!(fd.pfi.fi_openflags & O_EVTONLY) && file->vst_dev == (uint32_t)device &&
                bsearch(&file->vst_ino, inodes, count, sizeof(*inodes), compare_inode)) {
                free(fds);
                return 1;
            }
        }
        free(fds);
        break;
    }
    // A mapping can outlive its descriptor.
    struct proc_regionwithpathinfo region;
    uint64_t address = 0;
    for (;;) {
        int result = proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, sizeof(region));
        if (result <= 0 && (errno == EINVAL || unavailable_reference())) break;
        if (result != sizeof(region)) return 1;
        const struct vinfo_stat *file = &region.prp_vip.vip_vi.vi_stat;
        if (file->vst_dev == (uint32_t)device &&
            bsearch(&file->vst_ino, inodes, count, sizeof(*inodes), compare_inode)) return 1;
        uint64_t next = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size;
        if (next <= address) return 1;
        address = next;
    }
    return 0;
}

int lw_database_files_unused(dev_t device, const ino_t *sorted_inodes, size_t count) {
    if (!count) return 1;
    int size = proc_listpids(PROC_UID_ONLY, geteuid(), NULL, 0);
    while (size > 0 && size <= INT_MAX / 2) {
        size *= 2;
        pid_t *pids = malloc(size);
        if (!pids) return 0;
        int used = proc_listpids(PROC_UID_ONLY, geteuid(), pids, size);
        if (used >= size - (int)sizeof(*pids)) {
            free(pids);
            continue;
        }
        for (int i = 0; i < used / (int)sizeof(*pids); ++i) {
            if (pids[i] > 0 && database_files_open(pids[i], device, sorted_inodes, count)) {
                free(pids);
                return 0;
            }
        }
        free(pids);
        return used > 0;
    }
    return 0;
}

lw_process_state lw_check_recorded_supervisor(pid_t pid, uint64_t start, const char *executable,
                                              const char *home, const char *site, const char *mode) {
    if (pid <= 1) return LW_PROCESS_UNKNOWN;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
        info.pbi_status == SZOMB)
        return check_missing_supervisor(pid, start);
    if (info.pbi_uid != geteuid()) return LW_PROCESS_UNKNOWN;
    if (process_start(&info) != start) return LW_PROCESS_STOPPED;
    char path[LW_MAX_PROCESS_PATH] = {0};
    uint64_t current_start;
    if (supervisor_arguments_match(pid, home, site, mode) &&
        lw_identity(pid, &current_start, path, sizeof(path)) && current_start == start &&
        memchr(path, '\0', sizeof(path)) != NULL && strcmp(path, executable) == 0)
        return LW_PROCESS_RUNNING;
    return check_missing_supervisor(pid, start);
}

// Diagnostic only. A different executable path never grants ownership.
int lw_supervisor_changed_path(pid_t pid, uint64_t start, const char *executable,
                               const char *home, const char *site, const char *mode,
                               char *path, uint32_t size) {
    uint64_t observed_start;
    if (pid <= 1 || !supervisor_arguments_match(pid, home, site, mode) ||
        !lw_identity(pid, &observed_start, path, size) || observed_start != start ||
        memchr(path, '\0', size) == NULL) return 0;
    return strcmp(path, executable) != 0;
}

int lw_reap_child(pid_t pid, int *exit_code, int *signal_number) {
    int status;
    pid_t result;
    do { result = waitpid(pid, &status, WNOHANG); } while (result < 0 && errno == EINTR);
    if (result <= 0) return result;
    *exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    *signal_number = WIFSIGNALED(status) ? WTERMSIG(status) : 0;
    return 1;
}

// EOF means the caller died before it could publish the identity.
pid_t lw_spawn(const char *path, char *const argv[], char *const envp[],
               const char *directory, int output, int *gate) {
    int fds[2];
    if (pipe(fds) < 0) return -1;
    if (fcntl(fds[1], F_SETFD, FD_CLOEXEC) < 0 || fcntl(fds[1], F_SETNOSIGPIPE, 1) < 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    pid_t pid = fork();
    if (pid == 0) {
        close(fds[1]);
        char token;
        ssize_t n;
        do { n = read(fds[0], &token, 1); } while (n < 0 && errno == EINTR);
        if (n != 1) _exit(125);
        close(fds[0]);
        // A Swift executor thread can have signals masked. The service must
        // receive its own lifecycle signals after exec.
        sigset_t unblocked;
        if (sigemptyset(&unblocked) < 0 || sigprocmask(SIG_SETMASK, &unblocked, NULL) < 0)
            _exit(126);
        int input = open("/dev/null", O_RDONLY);
        if (input < 0 || dup2(input, STDIN_FILENO) < 0 ||
            dup2(output, STDOUT_FILENO) < 0 || dup2(output, STDERR_FILENO) < 0 ||
            setsid() < 0 || chdir(directory) < 0) _exit(126);
        close(input);
        if (output > STDERR_FILENO) close(output);
        execve(path, argv, envp);
        _exit(127);
    }
    close(fds[0]);
    if (pid < 0) close(fds[1]);
    else *gate = fds[1];
    return pid;
}
