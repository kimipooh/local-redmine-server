#include <stdint.h>
#include <sys/types.h>
#include <sys/proc_info.h>

enum { LW_MAX_PROCESS_PATH = PROC_PIDPATHINFO_MAXSIZE };

int lw_identity(pid_t pid, uint64_t *start, char *path, uint32_t size);
typedef enum {
    LW_PROCESS_STOPPED, LW_PROCESS_RUNNING, LW_PROCESS_UNKNOWN
} lw_process_state;
lw_process_state lw_check_recorded_process(pid_t pid, uint64_t start, const char *executable);
lw_process_state lw_check_recorded_supervisor(pid_t pid, uint64_t start, const char *executable,
                                              const char *home, const char *site, const char *mode);
int lw_supervisor_changed_path(pid_t pid, uint64_t start, const char *executable,
                               const char *home, const char *site, const char *mode,
                               char *path, uint32_t size);
int lw_database_arguments_match(pid_t pid, const char *defaults_argument);
int lw_configuration_arguments_match(pid_t pid, const char *option, const char *path);
int lw_master_title_matches(pid_t pid, const char *title);
int lw_process_has_open_file(pid_t pid, const char *path);
int lw_database_file_unused(const char *path);
int lw_database_files_unused(dev_t device, const ino_t *sorted_inodes, size_t count);
int lw_reap_child(pid_t pid, int *exit_code, int *signal_number);
pid_t lw_spawn(const char *path, char *const argv[], char *const envp[],
               const char *directory, int output, int *gate);
