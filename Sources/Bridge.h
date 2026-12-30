#ifndef VMM_BRIDGE_H
#define VMM_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

typedef void (*vmm_notify_fn)(uint64_t ctx);

uint64_t vmm_next_callback_id(void);

typedef struct VmmVt VmmVt;
typedef struct VmmDownload VmmDownload;
typedef struct VmmShell VmmShell;
typedef struct VmmControl VmmControl;
typedef struct VmmBackup VmmBackup;
typedef struct VmmApt VmmApt;

typedef struct {
    uint8_t len;
    uint8_t present;
    uint8_t data[62];
} vmm_str64_t;

typedef struct {
    uint8_t *ptr;
    size_t len;
    int32_t code;
    uint8_t present;
} vmm_buf_t;

typedef struct {
    uint32_t cols;
    uint32_t rows;
    uint32_t scrollback_len;
    uint32_t cursor_row;
    uint32_t cursor_col;
    uint32_t flags;
    uint64_t revision;
} vmm_vt_state_t;

typedef struct {
    uint32_t codepoint;
    uint32_t resolved_fg;
    uint32_t resolved_bg;
    uint8_t fg_tag;
    uint8_t fg_r;
    uint8_t fg_g;
    uint8_t fg_b;
    uint8_t bg_tag;
    uint8_t bg_r;
    uint8_t bg_g;
    uint8_t bg_b;
    uint8_t style;
    uint8_t continuation;
    uint8_t has_extra;
    uint8_t _pad;
} vmm_vt_cell_t;

void vmm_buf_free(vmm_buf_t buf);
vmm_buf_t vmm_call(const uint8_t *req_ptr, size_t req_len);

VmmVt *vmm_vt_new(uint32_t cols, uint32_t rows);
void vmm_vt_free(VmmVt *vt);
vmm_buf_t vmm_vt_feed(VmmVt *vt, const uint8_t *text_ptr, size_t text_len);
void vmm_vt_resize(VmmVt *vt, uint32_t cols, uint32_t rows);
void vmm_vt_prepare_new_session(VmmVt *vt);
void vmm_vt_clear(VmmVt *vt);
vmm_vt_state_t vmm_vt_state(const VmmVt *vt);
vmm_buf_t vmm_vt_window_title(const VmmVt *vt);
vmm_buf_t vmm_vt_shell_name(const VmmVt *vt);
vmm_buf_t vmm_vt_plain_text(const VmmVt *vt);
vmm_buf_t vmm_vt_text_range(const VmmVt *vt, ssize_t l0, ssize_t c0, ssize_t l1, ssize_t c1);
size_t vmm_vt_copy_line(const VmmVt *vt, ssize_t abs_line, vmm_vt_cell_t *dst, size_t cap);
vmm_str64_t vmm_vt_cell_grapheme(const VmmVt *vt, ssize_t abs_line, size_t col);
vmm_str64_t vmm_vt_encode_key(const VmmVt *vt, uint16_t key_code, uint32_t mods, vmm_str64_t chars, vmm_str64_t bare_chars);
vmm_buf_t vmm_vt_format_paste(const VmmVt *vt, const uint8_t *text_ptr, size_t text_len);

vmm_buf_t vmm_initial_steps_json(void);
vmm_buf_t vmm_visible_steps_json(const uint8_t *steps_ptr, size_t steps_len, bool cancelled);
vmm_str64_t vmm_step_face(vmm_str64_t id);
vmm_str64_t vmm_step_status(vmm_str64_t id, vmm_str64_t state);
vmm_str64_t vmm_format_bytes(double bytes);
double vmm_storage_min_center_x(double width, int64_t minimum, int64_t maximum, double min_width, double max_width, double knob_inset, double min_gap);
double vmm_clamped_panel_width(double width, double container_width, double min_width, double max_width, double min_main_width);
vmm_str64_t vmm_settings_tab_load(const uint8_t *dir_ptr, size_t dir_len);
bool vmm_settings_tab_save(const uint8_t *dir_ptr, size_t dir_len, const uint8_t *tab_ptr, size_t tab_len);
vmm_buf_t vmm_parse_proc_net_ports(const uint8_t *text_ptr, size_t text_len);

VmmDownload *vmm_download_start(const uint8_t *dir_ptr, size_t dir_len, bool rebuild, vmm_notify_fn notify, uint64_t ctx);
vmm_buf_t vmm_download_poll(VmmDownload *dl, bool *out_done, int32_t *out_status);
void vmm_download_free(VmmDownload *dl, bool wait);

VmmShell *vmm_shell_connect(const uint8_t *disk_ptr, size_t disk_len, const uint8_t *ip_ptr, size_t ip_len, uint16_t cols, uint16_t rows, vmm_notify_fn notify, uint64_t ctx);
vmm_buf_t vmm_shell_poll(VmmShell *sh, bool *out_done);
void vmm_shell_input(const VmmShell *sh, const uint8_t *data_ptr, size_t data_len);
void vmm_shell_resize(const VmmShell *sh, uint16_t cols, uint16_t rows);
void vmm_shell_free(VmmShell *sh);

VmmControl *vmm_control_start(const uint8_t *dir_ptr, size_t dir_len, vmm_notify_fn notify, uint64_t ctx, uint16_t *out_port);
vmm_buf_t vmm_control_next_request(const VmmControl *server, uint64_t *out_req_id);
void vmm_control_reply(const VmmControl *server, uint64_t req_id, const uint8_t *json_ptr, size_t json_len);
void vmm_control_free(VmmControl *server);

VmmBackup *vmm_backup_new(const uint8_t *disk_ptr, size_t disk_len, vmm_notify_fn notify, uint64_t ctx);
void vmm_backup_send(const VmmBackup *bk, const uint8_t *req_ptr, size_t req_len);
vmm_buf_t vmm_backup_poll(VmmBackup *bk);
void vmm_backup_free(VmmBackup *bk);

VmmApt *vmm_apt_start(const uint8_t *disk_ptr, size_t disk_len, const uint8_t *ip_ptr, size_t ip_len, vmm_notify_fn notify, uint64_t ctx);
vmm_buf_t vmm_apt_poll(VmmApt *apt);
void vmm_apt_cancel(const VmmApt *apt);
void vmm_apt_free(VmmApt *apt);

bool vmm_console_open(const uint8_t *disk_ptr, size_t disk_len, int32_t *out_in_fd, int32_t *out_out_fd);
bool vmm_host_memory_status(int32_t *out_available_pct, int32_t *out_pressure_level);

#endif
